import 'package:checks/checks.dart';
import 'package:conduit_core/utils/openwebui_message_payload.dart';
import 'package:conduit_core/utils/openwebui_source_parser.dart';
import 'package:test/test.dart';

void main() {
  group('parseOpenWebUISourceList', () {
    group('returns empty list for invalid input', () {
      test('null input', () {
        check(parseOpenWebUISourceList(null)).isEmpty();
      });

      test('non-list input', () {
        check(parseOpenWebUISourceList('string')).isEmpty();
        check(parseOpenWebUISourceList(42)).isEmpty();
        check(parseOpenWebUISourceList({})).isEmpty();
      });

      test('empty list', () {
        check(parseOpenWebUISourceList([])).isEmpty();
      });

      test('list of non-maps', () {
        check(parseOpenWebUISourceList([1, 'a', true])).isEmpty();
      });
    });

    group('parses single source', () {
      test('with id, name, and URL', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {
              'id': 'src-1',
              'name': 'Test Source',
              'url': 'https://example.com',
            },
          },
        ]);

        check(result).length.equals(1);
        check(result.first.id).equals('src-1');
        check(result.first.title).equals('Test Source');
        check(result.first.url).equals('https://example.com');
      });

      test('with top-level fields merged into source', () {
        final result = parseOpenWebUISourceList([
          {'id': 'top-id', 'name': 'Top Name', 'url': 'https://top.com'},
        ]);

        check(result).length.equals(1);
        check(result.first.id).equals('top-id');
        check(result.first.title).equals('Top Name');
        check(result.first.url).equals('https://top.com');
      });

      test('top-level fields do not override source fields', () {
        final result = parseOpenWebUISourceList([
          {
            'id': 'top-id',
            'name': 'Top Name',
            'source': {'id': 'source-id', 'name': 'Source Name'},
          },
        ]);

        check(result).length.equals(1);
        check(result.first.id).equals('source-id');
        check(result.first.title).equals('Source Name');
      });
    });

    group('deduplicates by ID', () {
      test('two entries with same source ID produce one result', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'same-id', 'name': 'First'},
            'document': ['snippet A'],
          },
          {
            'source': {'id': 'same-id', 'name': 'Second'},
            'document': ['snippet B'],
          },
        ]);

        check(result).length.equals(1);
        check(result.first.id).equals('same-id');
      });

      test('keeps top-level snippets from every deduplicated entry', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'same-id', 'name': 'Shared'},
            'snippet': 'snippet A',
          },
          {
            'source': {'id': 'same-id', 'name': 'Shared'},
            'snippet': 'snippet B',
          },
        ]);

        check(result).length.equals(1);
        check(result.first.snippet).equals('snippet A');
        check(result.first.metadata!['documents'] as List<dynamic>)
            .deepEquals(['snippet A', 'snippet B']);
      });

      test('different IDs produce separate results', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'id-1', 'name': 'First'},
          },
          {
            'source': {'id': 'id-2', 'name': 'Second'},
          },
        ]);

        check(result).length.equals(2);
      });
    });

    group('handles metadata', () {
      test('single metadata object is treated as array of one', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'meta-src'},
            'metadata': {'name': 'Meta Name', 'type': 'web'},
          },
        ]);

        check(result).length.equals(1);
        check(result.first.title).equals('Meta Name');
        check(result.first.type).equals('web');
      });

      test('metadata array', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'meta-src'},
            'metadata': [
              {'name': 'Meta 1'},
              {'name': 'Meta 2'},
            ],
            'document': ['doc1', 'doc2'],
          },
        ]);

        check(result).length.equals(1);
        check(result.first.metadata).isNotNull();
        final items = result.first.metadata!['items'] as List<dynamic>;
        check(items.length).equals(2);
      });

      test('metadata with URL extracts url', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'u-src'},
            'metadata': {'url': 'https://meta-url.com/page'},
          },
        ]);

        check(result).length.equals(1);
        check(result.first.url).equals('https://meta-url.com/page');
      });

      test('metadata source does not clobber canonical source url', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {
              'id': 'src-1',
              'name': 'Canonical Source',
              'url': 'https://crypto.com/article',
            },
            'metadata': {
              'name': 'crypto.com',
              'source': 'https://vertexaisearch.cloud.google.com/result',
            },
          },
        ]);

        check(result).length.equals(1);
        check(result.first.title).equals('crypto.com');
        check(result.first.url).equals('https://crypto.com/article');
      });

      test('duplicate IDs keep the first metadata label', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'shared'},
            'metadata': {'name': 'crypto.com'},
          },
          {
            'source': {'id': 'shared'},
            'metadata': {'name': 'vertexaisearch.google.com'},
          },
        ]);

        check(result).length.equals(1);
        check(result.first.title).equals('crypto.com');
      });
    });

    group('generates fallback IDs', () {
      test('missing source ID gets fallback and result id is null', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'name': 'No ID'},
          },
        ]);

        check(result).length.equals(1);
        check(result.first.id).isNull();
        check(result.first.title).equals('No ID');
      });

      test('multiple missing IDs get unique fallbacks', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'name': 'A'},
          },
          {
            'source': {'name': 'B'},
          },
        ]);

        check(result).length.equals(2);
        check(result[0].id).isNull();
        check(result[1].id).isNull();
      });
    });

    group('handles URLs in source.id field', () {
      test('URL as id is used as url and name', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'https://example.com/article'},
          },
        ]);

        check(result).length.equals(1);
        check(result.first.id).equals('https://example.com/article');
        check(result.first.url).equals('https://example.com/article');
        check(result.first.title).equals('https://example.com/article');
      });
    });

    group('extracts documents/snippets', () {
      test('document list items become snippets', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'doc-src'},
            'document': ['This is the snippet text.'],
          },
        ]);

        check(result).length.equals(1);
        check(result.first.snippet).equals('This is the snippet text.');
      });

      test('canonical top-level snippet survives persistence parsing', () {
        final result = parseOpenWebUISourceList([
          {
            'id': null,
            'title': 'Ollama Cloud',
            'url': 'https://docs.ollama.com/cloud',
            'snippet': 'Cloud-hosted Ollama models.',
            'type': 'web',
            'metadata': null,
          },
        ]);

        check(result).length.equals(1);
        check(result.first.title).equals('Ollama Cloud');
        check(result.first.url).equals('https://docs.ollama.com/cloud');
        check(result.first.snippet).equals('Cloud-hosted Ollama models.');
        check(result.first.type).equals('web');
      });

      test('empty document list yields null snippet', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'empty-doc'},
            'document': <String>[],
          },
        ]);

        check(result).length.equals(1);
        check(result.first.snippet).isNull();
      });

      test('whitespace-only documents yield null snippet', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'ws-doc'},
            'document': ['   '],
          },
        ]);

        check(result).length.equals(1);
        check(result.first.snippet).isNull();
      });

      test('multiple documents are accumulated', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'multi-doc'},
            'document': ['first', 'second'],
          },
        ]);

        check(result).length.equals(1);
        check(result.first.snippet).equals('first');
        final docs = result.first.metadata!['documents'] as List<dynamic>;
        check(docs).length.equals(2);
      });
    });

    // Open WebUI 0.13.5 numbers sources across the whole chat and saves each
    // document's number in `citation_ids`; a chat pushed back without them is
    // renumbered, and no longer matches what the model was shown.
    test('keeps saved citation numbers through the push back', () {
      final parsed = parseOpenWebUISourceList([
        {
          'source': {'id': 'file-tides', 'name': 'Tide tables'},
          'document': ['High water at 06:12.', 'Low water at 12:30.'],
          'metadata': [
            {'source': 'file-tides', 'name': 'Tide tables'},
            {'source': 'file-tides', 'name': 'Tide tables'},
          ],
          'citation_ids': [4, 4],
        },
        {
          'source': {'id': 'web', 'name': 'web_search'},
          'document': ['Moon phases.', 'Spring tides.'],
          'metadata': [
            {'source': 'https://moon.example/phases'},
            {'source': 'https://tides.example/spring'},
          ],
          'citation_ids': [2, 7],
        },
        // A source whose document text is empty keeps its number too.
        {
          'source': {'id': 'file-blank', 'name': 'Blank page'},
          'document': [''],
          'citation_ids': [5],
        },
        // An older server's source, and numbers Open WebUI would not use.
        for (final saved in <Object?>[null, 0, -1, '3', 2.5])
          {
            'source': {'id': 'old-$saved'},
            'document': ['Older text.'],
            'citation_ids': ?(saved == null ? null : [saved]),
          },
      ]);

      final pushed = convertSourcesToOpenWebUIFormat(parsed);
      check(pushed.map((entry) => entry['citation_ids']).toList()).deepEquals([
        [4, 4],
        [2],
        [7],
        [5],
        null,
        null,
        null,
        null,
        null,
      ]);
      check(
        convertSourcesToOpenWebUIFormat(parseOpenWebUISourceList(pushed))
            .map((entry) => entry['citation_ids'])
            .toList(),
      ).deepEquals(pushed.map((entry) => entry['citation_ids']).toList());
    });

    group('type extraction', () {
      test('type from source', () {
        final result = parseOpenWebUISourceList([
          {
            'source': {'id': 'typed', 'type': 'file'},
          },
        ]);

        check(result.first.type).equals('file');
      });

      test('type from top-level entry', () {
        final result = parseOpenWebUISourceList([
          {'id': 'typed', 'type': 'collection'},
        ]);

        check(result.first.type).equals('collection');
      });
    });
  });
}
