import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:checks/checks.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/local_document_extraction_service.dart';
import 'package:test/test.dart';

void main() {
  group('LocalDocumentExtractionService', () {
    test('exposes backend-neutral picker and filename helpers', () {
      check(kLocalDocumentPickerExtensions).contains('txt');
      check(kLocalDocumentPickerExtensions).contains('docx');
      check(isLocalDocumentFileNameSupported('README')).isTrue();
      check(isLocalDocumentFileNameSupported('archive.pdf')).isFalse();
      check(sanitizeLocalDocumentFilename('../private/bad\nnotes.txt'))
          .equals('bad_notes.txt');
    });

    test('extracts text with neutral stable identifiers', () async {
      final service = LocalDocumentExtractionService();
      final source = LocalDocumentSource.fromBytes(
        name: 'notes.txt',
        bytes: utf8.encode('Local content'),
      );

      final first = await service.prepare(source);
      final second = await service.prepare(source);

      check(first.id).equals(second.id);
      check(first.id).startsWith('ldoc_');
      check(first.name).equals('notes.txt');
      check(first.mimeType).equals('text/plain');
      check(first.extractedText).equals('Local content');
      check(first.truncated).isFalse();
    });

    test('supports consumer-specific stable identifier namespaces', () async {
      final document =
          await LocalDocumentExtractionService(documentIdPrefix: 'consumer_')
              .prepare(
                LocalDocumentSource.fromBytes(
                  name: 'notes.txt',
                  bytes: utf8.encode('Local content'),
                ),
              );

      check(document.id).startsWith('consumer_');
    });

    test('returns backend-neutral typed failures', () async {
      final service = LocalDocumentExtractionService(
        limits: const LocalDocumentExtractionLimits(maxSourceBytes: 2),
      );

      try {
        await service.prepare(
          LocalDocumentSource.fromBytes(
            name: 'notes.txt',
            bytes: utf8.encode('too large'),
          ),
        );
        fail('Expected LocalDocumentExtractionException');
      } on LocalDocumentExtractionException catch (error) {
        check(error.code).equals(LocalDocumentExtractionError.sourceTooLarge);
        check(error.documentName).equals('notes.txt');
      }
    });

    final docx = ZipEncoder().encodeBytes(
      Archive()
        ..add(
          ArchiveFile.string(
            '[Content_Types].xml',
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"/>',
          ),
        )
        ..add(
          ArchiveFile.string(
            'word/document.xml',
            '<w:document xmlns:w="urn:w"><w:body><w:p><w:r><w:t>${'x' * 100}'
                '</w:t></w:r></w:p></w:body></w:document>',
          ),
        ),
    );
    final pdf = utf8.encode('%PDF-fake');
    for (final (what, name, bytes, refusal) in [
      (
        'text in Latin-1',
        'tides.txt',
        [0xc3, 0x28],
        const FileRefusal(FileRefusalReason.notUtf8, name: 'tides.txt'),
      ),
      (
        'text in UTF-16 with its mark',
        'tides.txt',
        [0xff, 0xfe, 0x48, 0x00, 0x69, 0x00],
        const FileRefusal(FileRefusalReason.notUtf8, name: 'tides.txt'),
      ),
      for (final (order, bytes) in [
        ('low byte first', [0x48, 0x00, 0x69, 0x00]),
        ('high byte first', [0x00, 0x48, 0x00, 0x69]),
      ])
        (
          'text in UTF-16 without its mark, $order',
          'tides.txt',
          bytes,
          const FileRefusal(FileRefusalReason.notUtf8, name: 'tides.txt'),
        ),
      // Already UTF-8: saving it as that changes nothing.
      (
        'a log with a colour code',
        'tides.log',
        utf8.encode('\u001b[31mlow\u001b[0m'),
        const FileRefusal(FileRefusalReason.fileUnreadable, name: 'tides.log'),
      ),
      (
        'other data',
        'tides.txt',
        [0x61, 0x00, 0x62, 0x63, 0x64, 0x65, 0x66, 0x00],
        const FileRefusal(FileRefusalReason.fileUnreadable, name: 'tides.txt'),
      ),
      (
        'a PDF with too many pages',
        'tides.pdf',
        pdf,
        const FileRefusal(
          FileRefusalReason.tooManyPages,
          name: 'tides.pdf',
          limit: 3,
        ),
      ),
      (
        'a DOCX too large once unpacked',
        'tides.docx',
        docx,
        const FileRefusal(
          FileRefusalReason.unpacksTooLarge,
          name: 'tides.docx',
          limit: 1,
        ),
      ),
    ]) {
      test('$what is refused for that', () async {
        final service = LocalDocumentExtractionService(
          limits: const LocalDocumentExtractionLimits(
            maxPdfPages: 3,
            maxExpandedDocumentBytes: 30,
          ),
          pdfExtractor: (
            _, {
            required maxPages,
            required maxCharacters,
          }) async => const LocalPdfExtraction(text: '', pageCount: 4),
        );
        await check(
          service.prepare(
            LocalDocumentSource.fromBytes(name: name, bytes: bytes),
          ),
        ).throws<LocalDocumentExtractionException>(
          (error) => error.has((e) => e.refusal, 'refusal').equals(refusal),
        );
      });
    }

    test('a PDF with nothing to read it is of a type not read', () async {
      await check(
        LocalDocumentExtractionService().prepare(
          LocalDocumentSource.fromBytes(name: 'tides.pdf', bytes: pdf),
        ),
      ).throws<LocalDocumentExtractionException>(
        (error) => error
            .has((e) => e.refusal, 'refusal')
            .equals(
              const FileRefusal(
                FileRefusalReason.fileUnsupported,
                name: 'tides.pdf',
              ),
            ),
      );
    });
  });
}
