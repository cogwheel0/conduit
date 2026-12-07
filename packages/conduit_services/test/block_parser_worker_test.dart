@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_services/src/block_parser_worker.dart';
import 'package:conduit_services/src/message_blocks.dart';
import 'package:test/test.dart';

void main() {
  ChatMessage answer({
    String id = 'msg-1',
    String content = 'High water is at 06:12 [1].\n\n```html\n<p>Tide</p>\n```',
    bool streaming = false,
  }) => ChatMessage(
    id: id,
    role: 'assistant',
    content: content,
    timestamp: DateTime.utc(2026, 12, 7),
    isStreaming: streaming,
    sources: const <ChatSourceReference>[
      ChatSourceReference(
        id: 'src-1',
        title: 'Tide table',
        url: 'https://example.com/tides',
      ),
    ],
  );

  group('BlockParserWorker', () {
    test('stays lazy until first parse and disposes cleanly unused', () async {
      final worker = BlockParserWorker();
      expect(worker.isRunning, isFalse);
      expect(worker.isClosed, isFalse);

      await worker.dispose();
      expect(worker.isRunning, isFalse);
      expect(worker.isClosed, isTrue);
      expect(
        () => worker.parseBatch(<BatchBlockItem>[
          MessageBlockItem(message: answer(), carriedSources: const []),
        ]),
        throwsStateError,
      );
    });

    test(
      'matches inline parsing across batch and incremental stream',
      () async {
        final worker = BlockParserWorker();
        final inline = InlineBlockParser();
        addTearDown(() async {
          await worker.dispose();
          await inline.dispose();
        });

        final msg = answer();
        final version = ChatMessageVersion(
          id: 'v1',
          content: 'Earlier answer costs \$5 [1].',
          timestamp: DateTime.utc(2026, 12, 6),
          sources: msg.sources,
        );

        final batchItems = <BatchBlockItem>[
          MessageBlockItem(message: msg, carriedSources: const []),
          VersionBlockItem(version: version, carriedSources: const []),
        ];
        final workerBatch = await worker.parseBatch(batchItems);
        final inlineBatch = await inline.parseBatch(batchItems);
        expect(worker.isRunning, isTrue);
        expect(workerBatch.length, inlineBatch.length);
        for (var i = 0; i < workerBatch.length; i++) {
          expect(workerBatch[i].blocks, inlineBatch[i].blocks);
          expect(workerBatch[i].artifacts, inlineBatch[i].artifacts);
        }

        // Incremental streaming followed by final snapshot with release: true.
        final streamingMsg = answer(streaming: true);
        final chunks = <String>[
          'Paragraph one costs \$5 [1].\n\nParagraph two ',
          'Paragraph one costs \$5 [1].\n\nParagraph two keeps going.\n\n'
              '<details type="reasoning" done="false">\n<summary>Thinking</summary>',
        ];
        for (final chunk in chunks) {
          final req = StreamBlockRequest(
            streamId: 42,
            answer: streamingMsg,
            content: chunk,
            carriedSources: const [],
          );
          final got = await worker.parseStream(req);
          final expected = await inline.parseStream(req);
          expect(got.blocks, expected.blocks);
          expect(got.artifacts, expected.artifacts);
        }

        final finalReq = StreamBlockRequest(
          streamId: 42,
          answer: streamingMsg,
          content: chunks.last,
          streaming: false,
          carriedSources: const [],
          release: true,
        );
        final gotFinal = await worker.parseStream(finalReq);
        final expectedFinal = await inline.parseStream(finalReq);
        expect(gotFinal.blocks, expectedFinal.blocks);
        expect(gotFinal.artifacts, expectedFinal.artifacts);
      },
    );

    test('dispose during startup rejects pending work cleanly', () async {
      final worker = BlockParserWorker();
      final pending = worker.parseBatch(<BatchBlockItem>[
        MessageBlockItem(message: answer(), carriedSources: const []),
      ]);
      // Attach expectation before dispose triggers rejection.
      final rejected = expectLater(pending, throwsStateError);
      await worker.dispose();
      await rejected;
      expect(worker.isClosed, isTrue);
      expect(worker.isRunning, isFalse);
    });

    test(
      'dispose while running rejects registered in-flight work and exits',
      () async {
        final worker = BlockParserWorker();
        await worker.parseBatch(<BatchBlockItem>[
          MessageBlockItem(message: answer(), carriedSources: const []),
        ]);
        expect(worker.isRunning, isTrue);

        final inFlight = worker.parseBatch(<BatchBlockItem>[
          MessageBlockItem(
            message: answer(id: 'pending-1'),
            carriedSources: const [],
          ),
        ]);
        // On a warm worker the command is registered synchronously in _pending
        // before yielding to the event loop, so dispose() must cancel it.
        expect(worker.pendingCount, 1);
        final rejected = expectLater(inFlight, throwsStateError);
        await worker.dispose();
        await rejected;
        expect(worker.pendingCount, 0);
        expect(worker.isClosed, isTrue);
        expect(worker.isRunning, isFalse);
        expect(worker.hasExited, isTrue);
      },
    );

    test('close() followed by dispose() still awaits worker exit', () async {
      final worker = BlockParserWorker();
      await worker.parseBatch(<BatchBlockItem>[
        MessageBlockItem(message: answer(), carriedSources: const []),
      ]);
      expect(worker.isRunning, isTrue);
      expect(worker.hasExited, isFalse);

      worker.close();
      expect(worker.isClosed, isTrue);
      await worker.dispose();
      expect(worker.hasExited, isTrue);
    });

    test(
      'reports replacement checkpoint when citation numbers change at same cut '
      'and honors same-turn releaseStream on a warm worker',
      () async {
        final worker = BlockParserWorker();
        addTearDown(worker.dispose);

        const content = 'Paragraph one [1].\n\nParagraph two\n';
        final msgNoSources = answer(
          id: 'cite-stream',
          content: '',
          streaming: true,
        ).copyWith(sources: const <ChatSourceReference>[]);
        final msgWithSource = answer(
          id: 'cite-stream',
          content: '',
          streaming: true,
        );

        final first = await worker.parseStream(
          StreamBlockRequest(
            streamId: 7,
            answer: msgNoSources,
            content: content,
            carriedSources: const [],
          ),
        );
        expect(first.closedPrefix, isNotNull);
        expect(first.closedPrefix!.sourceNumbers, isEmpty);

        // Same prefix length, updated citation numbers: must emit a new
        // checkpoint rather than suppressing it by length alone.
        final second = await worker.parseStream(
          StreamBlockRequest(
            streamId: 7,
            answer: msgWithSource,
            content: content,
            carriedSources: const [],
          ),
        );
        expect(second.closedPrefix, isNotNull);
        expect(second.closedPrefix!.prefix, first.closedPrefix!.prefix);
        expect(second.closedPrefix!.sourceNumbers, <int>[1]);

        // Unchanged prefix and citation numbers: checkpoint is omitted.
        final third = await worker.parseStream(
          StreamBlockRequest(
            streamId: 7,
            answer: msgWithSource,
            content: '${content}more',
            carriedSources: const [],
          ),
        );
        expect(third.closedPrefix, isNull);

        // Warm worker same-turn parseStream + releaseStream: the release
        // command is ordered after the parse command so stream state is
        // removed and the next parse for stream 7 starts fresh (reporting
        // closedPrefix again).
        final inFlight = worker.parseStream(
          StreamBlockRequest(
            streamId: 7,
            answer: msgWithSource,
            content: '${content}more!',
            carriedSources: const [],
          ),
        );
        worker.releaseStream(7);
        await inFlight;

        final fresh = await worker.parseStream(
          StreamBlockRequest(
            streamId: 7,
            answer: msgWithSource,
            content: content,
            carriedSources: const [],
          ),
        );
        expect(fresh.closedPrefix, isNotNull);
      },
    );
  });

  group('MessageBlocks.prepare', () {
    test(
      'batches only cache misses and reuses hits without calling parser',
      () async {
        final cache = MessageBlocks();
        final counting = _CountingBlockParser();
        addTearDown(counting.dispose);

        final m1 = answer(id: 'm1', content: 'First answer.');
        final m2 = answer(
          id: 'm2',
          content: 'Second answer.\n\n```html\n<p>Card</p>\n```',
        );
        final entries = <PreparedBlockEntry>[
          MessageBlocks.entryForMessage(m1),
          MessageBlocks.entryForMessage(m2),
        ];

        final first = await cache.prepare(entries, counting);
        expect(counting.batchCalls, 1);
        expect(counting.batchItemCounts, <int>[2]);
        expect((cache.hits, cache.misses), (0, 2));
        expect(first[1].artifacts, hasLength(1));

        final second = await cache.prepare(entries, counting);
        expect(counting.batchCalls, 1);
        expect((cache.hits, cache.misses), (2, 2));
        expect(identical(second[0].blocks, first[0].blocks), isTrue);
        expect(identical(second[1].artifacts, first[1].artifacts), isTrue);

        // Only the changed message is sent in the next batch.
        final updatedEntries = <PreparedBlockEntry>[
          MessageBlocks.entryForMessage(m1),
          MessageBlocks.entryForMessage(
            m2.copyWith(content: 'Updated answer.'),
          ),
        ];
        final third = await cache.prepare(updatedEntries, counting);
        expect(counting.batchCalls, 2);
        expect(counting.batchItemCounts, <int>[2, 1]);
        expect((cache.hits, cache.misses), (3, 3));
        expect(third[1].artifacts, isEmpty);
      },
    );
  });
}

final class _CountingBlockParser implements BlockParser {
  final InlineBlockParser _inner = InlineBlockParser();
  int batchCalls = 0;
  final List<int> batchItemCounts = <int>[];

  @override
  bool get isClosed => _inner.isClosed;

  @override
  Future<List<ParsedBlocks>> parseBatch(List<BatchBlockItem> items) {
    batchCalls++;
    batchItemCounts.add(items.length);
    return _inner.parseBatch(items);
  }

  @override
  Future<ParsedBlocks> parseStream(StreamBlockRequest request) =>
      _inner.parseStream(request);

  @override
  void releaseStream(int streamId) => _inner.releaseStream(streamId);

  @override
  void close() => _inner.close();

  @override
  Future<void> dispose() => _inner.dispose();
}
