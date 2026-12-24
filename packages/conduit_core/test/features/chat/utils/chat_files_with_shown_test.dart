import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/utils/file_utils.dart';
import 'package:test/test.dart';

/// A file the model showed with Open WebUI's display_file tool.
Map<String, dynamic> shown(String id) => <String, dynamic>{
  'type': 'file',
  'id': id,
  'url': '/api/v1/files/$id/content',
  'name': '$id.pdf',
};

void main() {
  group('chatFileShownId', () {
    test('reads the id from a bare id or an Open WebUI file path', () {
      check(chatFileShownId({'url': 'f1'})).equals('f1');
      check(chatFileShownId({'url': '/api/v1/files/f1'})).equals('f1');
      check(chatFileShownId({'url': '/api/v1/files/f1/content'})).equals('f1');
      check(chatFileShownId({'id': 'f1'})).isNull();
      check(
        chatFileShownId({'url': '/api/v1/files/f1/content?token=abc'}),
      ).equals('f1');
      check(
        chatFileShownId({
          'url': 'https://example.com/api/v1/files/f1/content?x=1#y',
        }),
      ).equals('f1');
    });
  });

  test('chatFileName finds the name wherever a record has it', () {
    for (final (file, name) in <(Object?, String?)>[
      ({'name': 'a.pdf', 'filename': 'b.pdf'}, 'a.pdf'),
      ({'filename': 'b.pdf'}, 'b.pdf'),
      (
        {
          'filename': 'upload-123.pdf',
          'meta': {'name': 'Tide tables.pdf'},
        },
        'Tide tables.pdf',
      ),
      (
        {
          'meta': {'name': 'c.pdf'},
        },
        'c.pdf',
      ),
      (
        {
          'filename': ' ',
          'file': {
            'meta': {'name': 'd.pdf'},
          },
        },
        'd.pdf',
      ),
      ({'name': '', 'url': 'f1'}, null),
      ('f1', null),
    ]) {
      check(because: '$file', chatFileName(file)).equals(name);
    }
  });

  test('webReferenceOf takes an address on the web, never a file', () {
    WebReference? of(String url, [String type = 'text']) =>
        webReferenceOf({'type': type, 'url': url, 'name': url});
    final page = {
      'type': 'text',
      'url': 'https://tides.example/low',
      'name': 'https://tides.example/low',
      'file': {
        'meta': {'name': 'Tide tables'},
      },
    };
    check(webReferenceOf(page)).equals((
      title: 'Tide tables',
      address: Uri.parse('https://tides.example/low'),
    ));
    check(of('https://tides.example/a.pdf', 'file')?.address).isNotNull();
    for (final url in [
      'https://docs.example/guide?example=/api/v1/files/f1/content',
      'https://docs.example/api/v1/files/f1/content',
    ]) {
      check(because: url, of(url)?.address).equals(Uri.parse(url));
    }
    for (final url in ['intent://tides.example', 'javascript:alert(1)']) {
      check(because: url, of(url)).isNotNull();
      check(because: url, of(url)!.address).isNull();
    }
    for (final url in [
      'f1',
      '/api/v1/files/f1/content',
      'https://owui.example/api/v1/files/f1/content',
      'direct-local:tides',
    ]) {
      check(because: url, of(url, 'file')).isNull();
    }
  });

  group('chatFilesWithShown', () {
    test('a file the reply stores with a URL is not shown twice', () {
      final files = chatFilesWithShown(
        [
          {'type': 'file', 'url': 'f1'},
        ],
        [shown('f1'), shown('f2')],
      );

      check(files.map(chatFileShownId)).deepEquals(['f1', 'f2']);
    });

    test('a stored file with no URL, which shows nothing, does not hide the '
        'file the model showed', () {
      final files = chatFilesWithShown(
        [
          {'type': 'file', 'id': 'f1'},
        ],
        [shown('f1')],
      );

      check(files.map(chatFileShownId)).deepEquals([null, 'f1']);
    });

    test('an attachment hides a shown file only while the reply stores no '
        'files', () {
      check(
        chatFilesWithShown(null, [shown('f1')], attachmentIds: ['f1']),
      ).isEmpty();
      check(
        chatFilesWithShown(
          [
            {'type': 'file', 'url': 'f2'},
          ],
          [shown('f1')],
          attachmentIds: ['f1'],
        ).map(chatFileShownId),
      ).deepEquals(['f2', 'f1']);
    });
  });
}
