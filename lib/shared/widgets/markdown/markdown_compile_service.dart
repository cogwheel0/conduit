import 'dart:async';
import 'dart:collection';
import 'dart:isolate';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:riverpod/riverpod.dart';
import 'package:html_unescape/html_unescape.dart';
import 'package:markdown/markdown.dart' as md;

import 'package:conduit_core/services/performance_profiler.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_markdown/conduit_markdown.dart';

import 'compiled_markdown_document.dart';

import 'package:conduit_core/utils/streaming_markdown_preparation.dart';

import 'renderer/latex_preprocessor.dart';

const int markdownSynchronousCompileThreshold = 384;
const int markdownSynchronousPrepareThreshold = 768;
const Duration markdownWorkerIdleTimeout = Duration(seconds: 30);
const int _markdownPrewarmPrepareBatchSize = 8;
const Set<String> _groupableCompiledDetailTypes = {'tool_calls'};
final _detailsAttributeUnescape = HtmlUnescape();

enum MarkdownPrepareExecutionPath {
  synchronous,
  webSynchronous,
  asyncBackend,
  fallbackSync,
  memoized,
}

final _compiledMarkdownCache = _CompiledMarkdownCache();
var _compiledMarkdownCacheEpoch = 0;

void _evictCompiledMarkdownCache() {
  _compiledMarkdownCacheEpoch += 1;
  _compiledMarkdownCache.clear();
}

void debugResetCompiledMarkdownCache() => _evictCompiledMarkdownCache();

int debugCompiledMarkdownCacheSize() => _compiledMarkdownCache.length;

int debugCompiledMarkdownCacheCapacity() => _CompiledMarkdownCache._maxEntries;

List<String> debugCompiledMarkdownCacheKeys() => _compiledMarkdownCache.keys;

final markdownCompileServiceProvider = Provider<MarkdownCompileService>((ref) {
  final service = MarkdownCompileService(
    workerManager: ref.watch(workerManagerProvider),
  );
  ref.onDispose(service.dispose);
  return service;
});

String prepareMarkdownContent(String content, {required bool streaming}) =>
    prepareMarkdownContentCanonical(content, streaming: streaming);

String stripTrailingIncompleteToolCallDetails(String input) =>
    stripTrailingIncompleteToolCallDetailsCanonical(input);

CompiledMarkdownDocument compilePreparedMarkdownSync(String preparedContent) {
  final cached = _compiledMarkdownCache.read(preparedContent);
  if (cached != null) {
    return cached;
  }
  final compiled = _compilePreparedMarkdownDocument(preparedContent);
  return _compiledMarkdownCache.write(preparedContent, compiled);
}

class MarkdownCompileService {
  MarkdownCompileService({
    required WorkerManager workerManager,
    this.workerIdleTimeout = markdownWorkerIdleTimeout,
    @visibleForTesting this.debugOnPrepareExecution,
    @visibleForTesting this.debugPrepareContentOverride,
    @visibleForTesting this.debugOnPreparationPatch,
    @visibleForTesting this.debugCompilePreparedOverride,
    @visibleForTesting this.debugCompilePreparedBatchOverride,
  }) : _workerManager = workerManager,
       _backend = _MarkdownCompilerBackend(),
       _prepareBackend = _MarkdownPrepareBackend();

  final WorkerManager _workerManager;
  final Duration workerIdleTimeout;
  final _MarkdownCompilerBackend _backend;
  final _MarkdownPrepareBackend _prepareBackend;
  final StreamingMarkdownPreparationEngine _fallbackPrepareEngine =
      StreamingMarkdownPreparationEngine();
  static const int _settledPreparedMemoMaxEntries = 128;
  // Total raw+prepared character weight across memo entries.
  //
  // Settled preparation is deterministic per raw input, so remounting a row
  // can skip the full-string normalization passes entirely and go straight
  // to the compiled-document cache — but only if the memo still holds that
  // row's prepared text. The earlier fixed per-entry length cap excluded
  // exactly the largest bodies, so every remount of an over-cap row repeated
  // the async prepare behind the loading skeleton and the row grew late
  // mid-scroll while the timeline corrected around the moving extent
  // (issue #854). Evict by weight like the compiled cache instead. The
  // budget matches the worst-case footprint of the cap it replaces (128
  // entries of 65,536 raw and prepared characters), so mid-size bodies keep
  // their previous retention and the compiled document cache evicts before
  // this one does. Entries larger than the whole budget are still refused.
  static const int _settledPreparedMemoMaxWeight = 16777216;
  int _settledPreparedMemoWeight = 0;
  final LinkedHashMap<String, String> _settledPreparedMemo =
      LinkedHashMap<String, String>();
  final Map<String, Future<CompiledMarkdownDocument>> _inFlight =
      <String, Future<CompiledMarkdownDocument>>{};
  final Map<String, int> _inFlightCacheEpochs = <String, int>{};
  @visibleForTesting
  final void Function(MarkdownPrepareExecutionPath path)?
  debugOnPrepareExecution;
  @visibleForTesting
  final Future<String> Function(String content, bool streaming)?
  debugPrepareContentOverride;
  @visibleForTesting
  final void Function(MarkdownPreparationPatch patch)? debugOnPreparationPatch;
  @visibleForTesting
  final Future<CompiledMarkdownDocument> Function(String preparedContent)?
  debugCompilePreparedOverride;
  @visibleForTesting
  final Future<List<CompiledMarkdownDocument>> Function(
    List<String> preparedContents,
  )?
  debugCompilePreparedBatchOverride;
  bool _disposed = false;
  Timer? _workerIdleTimer;

  @visibleForTesting
  bool get debugCompilerWorkerRunning => _backend.isRunning;

  @visibleForTesting
  bool get debugPrepareWorkerRunning => _prepareBackend.isRunning;

  void _scheduleWorkerRetirement() {
    _workerIdleTimer?.cancel();
    _workerIdleTimer = null;
    if (_disposed || kIsWeb || workerIdleTimeout <= Duration.zero) {
      return;
    }
    _workerIdleTimer = Timer(workerIdleTimeout, retireIdleWorkers);
  }

  /// Releases isolate heaps after a quiet period. A backend refuses retirement
  /// while a request or startup is active, in which case its completion will
  /// schedule the next idle check.
  void retireIdleWorkers({bool clearCompiledCache = false}) {
    if (clearCompiledCache) {
      _evictCompiledMarkdownCache();
    }
    _workerIdleTimer?.cancel();
    _workerIdleTimer = null;
    _backend.retireIfIdle();
    _prepareBackend.retireIfIdle();
  }

  void handleMemoryPressure() {
    _settledPreparedMemo.clear();
    _settledPreparedMemoWeight = 0;
    retireIdleWorkers(clearCompiledCache: true);
  }

  CompiledMarkdownDocument? peekPrepared(String preparedContent) =>
      _compiledMarkdownCache.read(preparedContent);

  /// Cached prepared output for settled raw [content], or null.
  ///
  /// Settled preparation is deterministic per raw input, so remounting a row
  /// can skip the full-string normalization passes entirely and go straight
  /// to the compiled-document cache.
  String? peekSettledPrepared(String content) {
    final prepared = _settledPreparedMemo.remove(content);
    if (prepared == null) return null;
    _settledPreparedMemo[content] = prepared;
    return prepared;
  }

  void memoizeSettledPrepared(String content, String preparedContent) {
    final entryWeight = content.length + preparedContent.length;
    if (content.isEmpty || entryWeight > _settledPreparedMemoMaxWeight) {
      return;
    }
    final previous = _settledPreparedMemo.remove(content);
    if (previous != null) {
      _settledPreparedMemoWeight -= content.length + previous.length;
    }
    _settledPreparedMemo[content] = preparedContent;
    _settledPreparedMemoWeight += entryWeight;
    while (_settledPreparedMemoWeight > _settledPreparedMemoMaxWeight ||
        _settledPreparedMemo.length > _settledPreparedMemoMaxEntries) {
      final firstContent = _settledPreparedMemo.keys.first;
      final evicted = _settledPreparedMemo.remove(firstContent);
      if (evicted == null) {
        break;
      }
      _settledPreparedMemoWeight -= firstContent.length + evicted.length;
    }
  }

  bool shouldCompileSynchronously(
    String preparedContent, {
    bool widgetTest = false,
  }) =>
      widgetTest ||
      preparedContent.length <= markdownSynchronousCompileThreshold;

  bool shouldPrepareSynchronously(String content, {bool widgetTest = false}) =>
      widgetTest || content.length <= markdownSynchronousPrepareThreshold;

  CompiledMarkdownDocument compilePreparedSynchronously(
    String preparedContent,
  ) => compilePreparedMarkdownSync(preparedContent);

  Future<String> prepareContent(
    String content, {
    required bool streaming,
    bool allowSynchronous = false,
    bool widgetTest = false,
  }) async {
    if (content.isEmpty) {
      return '';
    }

    if (!streaming) {
      final memoized = peekSettledPrepared(content);
      if (memoized != null) {
        debugOnPrepareExecution?.call(MarkdownPrepareExecutionPath.memoized);
        return memoized;
      }
    }

    if (allowSynchronous &&
        shouldPrepareSynchronously(content, widgetTest: widgetTest)) {
      debugOnPrepareExecution?.call(MarkdownPrepareExecutionPath.synchronous);
      final prepared = prepareMarkdownContent(content, streaming: streaming);
      if (!streaming) memoizeSettledPrepared(content, prepared);
      return prepared;
    }

    if (kIsWeb) {
      debugOnPrepareExecution?.call(
        MarkdownPrepareExecutionPath.webSynchronous,
      );
      final prepared = prepareMarkdownContent(content, streaming: streaming);
      if (!streaming) memoizeSettledPrepared(content, prepared);
      return prepared;
    }

    final profileEnabled = PerformanceProfiler.isEnabled;
    final taskKey = PerformanceProfiler.instance.startTask(
      'markdown_prepare',
      scope: 'markdown',
      key: 'markdown_prepare:${content.hashCode}:${content.length}:$streaming',
      data: {
        'mode': 'full',
        'inputCharacters': content.length,
        if (profileEnabled) 'inputUtf8Bytes': utf8.encode(content).length,
        'streaming': streaming,
      },
    );

    try {
      final prepared =
          await debugPrepareContentOverride?.call(content, streaming) ??
          await _prepareBackend.prepareContent(content, streaming: streaming);
      debugOnPrepareExecution?.call(MarkdownPrepareExecutionPath.asyncBackend);
      if (!streaming) memoizeSettledPrepared(content, prepared);
      PerformanceProfiler.instance.finishTask(
        taskKey,
        data: {
          'status': 'ok',
          'mode': 'full',
          'streaming': streaming,
          'outputCharacters': prepared.length,
          if (profileEnabled) 'outputUtf8Bytes': utf8.encode(prepared).length,
        },
      );
      return prepared;
    } catch (error) {
      // Stopped while it waited: nothing shows it, so the content is not
      // prepared here instead, on the isolate the app draws on.
      if (_disposed) {
        PerformanceProfiler.instance.finishTask(
          taskKey,
          data: {'status': 'disposed', 'streaming': streaming},
        );
        return content;
      }
      final fallback = prepareMarkdownContent(content, streaming: streaming);
      if (!streaming) memoizeSettledPrepared(content, fallback);
      debugOnPrepareExecution?.call(MarkdownPrepareExecutionPath.fallbackSync);
      PerformanceProfiler.instance.finishTask(
        taskKey,
        data: {
          'status': 'fallback_sync',
          'mode': 'fallback_sync',
          'streaming': streaming,
          'outputCharacters': fallback.length,
          if (profileEnabled) 'outputUtf8Bytes': utf8.encode(fallback).length,
          'error': error.toString(),
        },
      );
      return fallback;
    } finally {
      _scheduleWorkerRetirement();
    }
  }

  Future<MarkdownPreparationPatch> prepareStreamingContent(
    MarkdownPreparationRequest request, {
    bool allowSynchronous = false,
    bool widgetTest = false,
  }) async {
    final shouldRunSynchronously =
        allowSynchronous &&
        shouldPrepareSynchronously(request.content, widgetTest: widgetTest);
    if (shouldRunSynchronously || kIsWeb) {
      final patch = _fallbackPrepareEngine.prepare(request);
      debugOnPrepareExecution?.call(
        kIsWeb
            ? MarkdownPrepareExecutionPath.webSynchronous
            : MarkdownPrepareExecutionPath.synchronous,
      );
      debugOnPreparationPatch?.call(patch);
      return patch;
    }

    final taskKey = PerformanceProfiler.instance.startTask(
      'markdown_prepare',
      scope: 'markdown',
      key: 'markdown_prepare:${request.sessionId}:${request.revision}',
      data: {
        'session': request.sessionId,
        'revision': request.revision,
        'baseRevision': request.expectedBaseRevision,
        'inputCharacters': request.content.length,
        if (request.collectMetrics)
          'inputUtf8Bytes': utf8.encode(request.content).length,
        'streaming': request.streaming,
      },
    );

    try {
      final patch = await _prepareBackend.prepareStreamingContent(request);
      debugOnPrepareExecution?.call(MarkdownPrepareExecutionPath.asyncBackend);
      debugOnPreparationPatch?.call(patch);
      _finishPreparationTask(taskKey, patch, status: 'ok');
      return patch;
    } catch (error) {
      // Stopped while it waited: a stale answer, prepared nowhere.
      if (_disposed) {
        final patch = MarkdownPreparationPatch(
          sessionId: request.sessionId,
          revision: request.revision,
          baseRevision: request.expectedBaseRevision,
          rawRetainLength: 0,
          preparedRetainLength: 0,
          replacementTail: '',
          logicalPreparedLength: 0,
          mode: MarkdownPreparationMode.stale,
          fallbackReason: 'disposed',
          metrics: const MarkdownPreparationMetrics.empty(),
        );
        _finishPreparationTask(taskKey, patch, status: 'disposed');
        return patch;
      }
      final patch = _fallbackPrepareEngine.prepare(request);
      debugOnPrepareExecution?.call(MarkdownPrepareExecutionPath.fallbackSync);
      debugOnPreparationPatch?.call(patch);
      _finishPreparationTask(
        taskKey,
        patch,
        status: 'fallback_sync',
        error: error,
      );
      return patch;
    } finally {
      _scheduleWorkerRetirement();
    }
  }

  Future<void> releaseStreamingPreparationSession(String sessionId) async {
    _fallbackPrepareEngine.release(sessionId);
    if (kIsWeb) return;
    try {
      await _prepareBackend.releaseSession(sessionId);
    } catch (_) {
      // The isolate may already have exited; its session state is gone with it.
    } finally {
      _scheduleWorkerRetirement();
    }
  }

  void _finishPreparationTask(
    String taskKey,
    MarkdownPreparationPatch patch, {
    required String status,
    Object? error,
  }) {
    final metrics = patch.metrics;
    PerformanceProfiler.instance.finishTask(
      taskKey,
      data: {
        'status': status,
        'mode': patch.mode.name,
        'revision': patch.revision,
        'baseRevision': patch.baseRevision,
        'callCount': metrics.callCount,
        'inputCharacters': metrics.inputCharacters,
        'inputUtf8Bytes': metrics.inputUtf8Bytes,
        'processedCharacters': metrics.processedCharacters,
        'processedUtf8Bytes': metrics.processedUtf8Bytes,
        'retainedRawCharacters': metrics.retainedRawCharacters,
        'retainedPreparedCharacters': metrics.retainedPreparedCharacters,
        'replacementCharacters': metrics.replacementCharacters,
        'replacementUtf8Bytes': metrics.replacementUtf8Bytes,
        'outputCharacters': metrics.outputCharacters,
        'outputUtf8Bytes': metrics.outputUtf8Bytes,
        if (patch.fallbackReason != null)
          'fallbackReason': patch.fallbackReason!,
        if (error != null) 'error': error.toString(),
      },
    );
  }

  Future<CompiledMarkdownDocument> compilePrepared(
    String preparedContent, {
    bool allowSynchronous = false,
    bool widgetTest = false,
    bool cacheResult = true,
  }) {
    if (preparedContent.trim().isEmpty) {
      return SynchronousFuture(const CompiledMarkdownDocument.empty());
    }

    final cached = _compiledMarkdownCache.read(preparedContent);
    if (cached != null) {
      PerformanceProfiler.instance.instant(
        'markdown_cache_hit',
        scope: 'markdown',
        data: {'length': preparedContent.length},
      );
      return SynchronousFuture(cached);
    }

    if (allowSynchronous &&
        shouldCompileSynchronously(preparedContent, widgetTest: widgetTest)) {
      final document = cacheResult
          ? compilePreparedSynchronously(preparedContent)
          : _compilePreparedMarkdownDocument(preparedContent);
      return SynchronousFuture(document);
    }

    if (kIsWeb) {
      final document = cacheResult
          ? compilePreparedSynchronously(preparedContent)
          : _compilePreparedMarkdownDocument(preparedContent);
      return SynchronousFuture(document);
    }

    final inFlight = _inFlight[preparedContent];
    if (inFlight != null) {
      if (!cacheResult) return inFlight;
      final inFlightCacheEpoch = _inFlightCacheEpochs[preparedContent];
      return inFlight.then(
        (document) =>
            !_disposed && inFlightCacheEpoch == _compiledMarkdownCacheEpoch
            ? _compiledMarkdownCache.write(preparedContent, document)
            : document,
      );
    }

    final cacheEpoch = _compiledMarkdownCacheEpoch;

    final taskKey = PerformanceProfiler.instance.startTask(
      'markdown_compile',
      scope: 'markdown',
      key: 'markdown:${preparedContent.hashCode}:${preparedContent.length}',
      data: {'length': preparedContent.length},
    );
    final primaryCompile =
        debugCompilePreparedOverride?.call(preparedContent) ??
        _backend
            .compilePrepared(preparedContent)
            .then(CompiledMarkdownDocument.fromMap);
    final future = primaryCompile
        .catchError((Object error, StackTrace stackTrace) async {
          try {
            final workerResult = await _workerManager
                .schedule<Map<String, Object?>, Map<String, Object?>>(
                  _compilePreparedMarkdownDocumentWorker,
                  <String, Object?>{'preparedContent': preparedContent},
                  debugLabel: 'markdown_compile_fallback',
                );
            PerformanceProfiler.instance.instant(
              'markdown_compile_fallback_worker',
              scope: 'markdown',
              data: {'length': preparedContent.length},
            );
            return CompiledMarkdownDocument.fromMap(workerResult);
          } catch (_) {
            final fallback = _compilePreparedMarkdownDocument(preparedContent);
            PerformanceProfiler.instance.finishTask(
              taskKey,
              data: {
                'status': 'fallback',
                'error': error.toString(),
                'nodes': fallback.nodes.length,
              },
            );
            return fallback;
          }
        })
        .then((document) {
          if (_disposed) {
            return document;
          }
          final cachedDocument =
              cacheResult && cacheEpoch == _compiledMarkdownCacheEpoch
              ? _compiledMarkdownCache.write(preparedContent, document)
              : document;
          PerformanceProfiler.instance.finishTask(
            taskKey,
            data: {
              'status': 'ok',
              'nodes': cachedDocument.nodes.length,
              'weight': cachedDocument.estimatedWeight,
            },
          );
          return cachedDocument;
        })
        .whenComplete(() {
          _inFlight.remove(preparedContent);
          _inFlightCacheEpochs.remove(preparedContent);
          _scheduleWorkerRetirement();
        });

    _inFlight[preparedContent] = future;
    _inFlightCacheEpochs[preparedContent] = cacheEpoch;
    return future;
  }

  Future<List<CompiledMarkdownDocument>> compilePreparedBatch(
    Iterable<String> preparedContents, {
    bool allowSynchronous = false,
    bool widgetTest = false,
    bool cacheResults = true,
  }) async {
    final contents = preparedContents.toList(growable: false);
    if (contents.isEmpty) {
      return const <CompiledMarkdownDocument>[];
    }

    final resolved = List<CompiledMarkdownDocument?>.filled(
      contents.length,
      null,
    );
    final pendingByContent = <String, Future<CompiledMarkdownDocument>>{};
    final asyncMisses = <String>{};

    for (var index = 0; index < contents.length; index += 1) {
      final preparedContent = contents[index];
      if (preparedContent.trim().isEmpty) {
        resolved[index] = const CompiledMarkdownDocument.empty();
        continue;
      }

      final cached = _compiledMarkdownCache.read(preparedContent);
      if (cached != null) {
        PerformanceProfiler.instance.instant(
          'markdown_cache_hit',
          scope: 'markdown',
          data: {'length': preparedContent.length},
        );
        resolved[index] = cached;
        continue;
      }

      if (allowSynchronous &&
          shouldCompileSynchronously(preparedContent, widgetTest: widgetTest)) {
        resolved[index] = cacheResults
            ? compilePreparedSynchronously(preparedContent)
            : _compilePreparedMarkdownDocument(preparedContent);
        continue;
      }

      if (kIsWeb) {
        resolved[index] = cacheResults
            ? compilePreparedSynchronously(preparedContent)
            : _compilePreparedMarkdownDocument(preparedContent);
        continue;
      }

      final inFlight = _inFlight[preparedContent];
      if (inFlight != null) {
        final inFlightCacheEpoch = _inFlightCacheEpochs[preparedContent];
        pendingByContent[preparedContent] = cacheResults
            ? inFlight.then(
                (document) =>
                    !_disposed &&
                        inFlightCacheEpoch == _compiledMarkdownCacheEpoch
                    ? _compiledMarkdownCache.write(preparedContent, document)
                    : document,
              )
            : inFlight;
        continue;
      }

      asyncMisses.add(preparedContent);
    }

    if (asyncMisses.isNotEmpty) {
      pendingByContent.addAll(
        _startBatchCompile(
          asyncMisses.toList(growable: false),
          cacheResults: cacheResults,
        ),
      );
    }

    final indexedPending =
        <({int index, Future<CompiledMarkdownDocument> future})>[];
    for (var index = 0; index < contents.length; index += 1) {
      if (resolved[index] != null) {
        continue;
      }
      final future = pendingByContent[contents[index]];
      if (future == null) {
        resolved[index] = const CompiledMarkdownDocument.empty();
        continue;
      }
      indexedPending.add((index: index, future: future));
    }

    if (indexedPending.isNotEmpty) {
      final documents = await Future.wait(
        indexedPending.map((entry) => entry.future),
      );
      for (var index = 0; index < indexedPending.length; index += 1) {
        resolved[indexedPending[index].index] = documents[index];
      }
    }

    return List<CompiledMarkdownDocument>.unmodifiable(
      resolved.cast<CompiledMarkdownDocument>(),
    );
  }

  void prewarmPrepared(Iterable<String> preparedContents) {
    if (_disposed) {
      return;
    }
    final pendingContents = <String>{};
    for (final preparedContent in preparedContents) {
      if (preparedContent.trim().isEmpty ||
          _compiledMarkdownCache.contains(preparedContent) ||
          _inFlight.containsKey(preparedContent)) {
        continue;
      }
      pendingContents.add(preparedContent);
    }
    if (pendingContents.isEmpty) {
      return;
    }
    unawaited(compilePreparedBatch(pendingContents));
  }

  /// Normalizes raw Markdown before prewarming without running long, multi-pass
  /// preprocessing on the UI isolate.
  Future<void> prewarmContents(
    Iterable<String> contents, {
    required bool streaming,
    bool widgetTest = false,
  }) async {
    if (_disposed) {
      return;
    }
    final seenContents = <String>{};
    final pendingBatch = <String>[];

    Future<void> prepareAndSubmitBatch() async {
      final batch = List<String>.unmodifiable(pendingBatch);
      pendingBatch.clear();
      final preparedBatch = await Future.wait<String>(
        batch.map(
          (content) => prepareContent(
            content,
            streaming: streaming,
            // Production prewarming must never spend even the "small input"
            // normalization budget on the UI isolate. Widget tests opt into
            // the synchronous path because they lack native worker isolates.
            allowSynchronous: widgetTest,
            widgetTest: widgetTest,
          ),
        ),
      );
      if (_disposed) return;
      // Submit and release one bounded preparation batch at a time so a long
      // transcript cannot retain every normalized slice simultaneously.
      await compilePreparedBatch(
        preparedBatch,
        allowSynchronous: widgetTest,
        widgetTest: widgetTest,
      );
      // Even a test/backend implementation that completes synchronously must
      // yield between admission batches. This keeps trimming and hashing a
      // large transcript from monopolizing the UI isolate before the first
      // background preparation result arrives.
      await Future<void>.delayed(Duration.zero);
    }

    for (final content in contents) {
      if (_disposed) return;
      if (content.trim().isEmpty || !seenContents.add(content)) continue;
      pendingBatch.add(content);
      if (pendingBatch.length == _markdownPrewarmPrepareBatchSize) {
        await prepareAndSubmitBatch();
      }
    }
    if (pendingBatch.isNotEmpty) {
      await prepareAndSubmitBatch();
    }
  }

  void dispose() {
    _disposed = true;
    _workerIdleTimer?.cancel();
    _workerIdleTimer = null;
    _inFlight.clear();
    _inFlightCacheEpochs.clear();
    _backend.dispose();
    _prepareBackend.dispose();
  }

  Map<String, Future<CompiledMarkdownDocument>> _startBatchCompile(
    List<String> preparedContents, {
    required bool cacheResults,
  }) {
    if (preparedContents.isEmpty) {
      return const <String, Future<CompiledMarkdownDocument>>{};
    }
    if (preparedContents.length == 1) {
      final preparedContent = preparedContents.single;
      return <String, Future<CompiledMarkdownDocument>>{
        preparedContent: compilePrepared(
          preparedContent,
          cacheResult: cacheResults,
        ),
      };
    }

    final requestContents = List<String>.unmodifiable(preparedContents);
    final cacheEpoch = _compiledMarkdownCacheEpoch;
    final requestIndexByContent = <String, int>{
      for (var index = 0; index < requestContents.length; index += 1)
        requestContents[index]: index,
    };
    final totalLength = requestContents.fold<int>(
      0,
      (sum, value) => sum + value.length,
    );
    final taskKey = PerformanceProfiler.instance.startTask(
      'markdown_compile_batch',
      scope: 'markdown',
      key:
          'markdown_batch:${requestContents.length}:$totalLength:${Object.hashAll(requestContents)}',
      data: {'count': requestContents.length, 'totalLength': totalLength},
    );

    final sharedFuture = _compilePreparedBatchAsync(
      requestContents,
      taskKey,
      cacheResults: cacheResults,
      cacheEpoch: cacheEpoch,
    );
    final entryFutures = <String, Future<CompiledMarkdownDocument>>{};
    for (final preparedContent in requestContents) {
      final documentIndex = requestIndexByContent[preparedContent]!;
      late final Future<CompiledMarkdownDocument> entryFuture;
      entryFuture = sharedFuture
          .then((documents) => documents[documentIndex])
          .whenComplete(() {
            if (_inFlight[preparedContent] == entryFuture) {
              _inFlight.remove(preparedContent);
              _inFlightCacheEpochs.remove(preparedContent);
            }
          });
      _inFlight[preparedContent] = entryFuture;
      _inFlightCacheEpochs[preparedContent] = cacheEpoch;
      entryFutures[preparedContent] = entryFuture;
    }
    return entryFutures;
  }

  Future<List<CompiledMarkdownDocument>> _compilePreparedBatchAsync(
    List<String> preparedContents,
    String taskKey, {
    required bool cacheResults,
    required int cacheEpoch,
  }) async {
    try {
      final documents =
          await debugCompilePreparedBatchOverride?.call(preparedContents) ??
          _documentsFromBatchMaps(
            await _backend.compilePreparedBatch(preparedContents),
          );
      return _cacheCompiledBatchDocuments(
        preparedContents,
        documents,
        taskKey: taskKey,
        status: 'ok',
        cacheResults: cacheResults,
        cacheEpoch: cacheEpoch,
      );
    } catch (error) {
      try {
        final workerResult = await _workerManager
            .schedule<Map<String, Object?>, List<Map<String, Object?>>>(
              _compilePreparedMarkdownDocumentsWorker,
              <String, Object?>{'preparedContents': preparedContents},
              debugLabel: 'markdown_compile_batch_fallback',
            );
        PerformanceProfiler.instance.instant(
          'markdown_compile_batch_fallback_worker',
          scope: 'markdown',
          data: {
            'count': preparedContents.length,
            'totalLength': preparedContents.fold<int>(
              0,
              (sum, value) => sum + value.length,
            ),
          },
        );
        final documents = _documentsFromBatchMaps(workerResult);
        return _cacheCompiledBatchDocuments(
          preparedContents,
          documents,
          taskKey: taskKey,
          status: 'fallback_worker',
          cacheResults: cacheResults,
          cacheEpoch: cacheEpoch,
        );
      } catch (_) {
        final documents = preparedContents
            .map(_compilePreparedMarkdownDocument)
            .toList(growable: false);
        return _cacheCompiledBatchDocuments(
          preparedContents,
          documents,
          taskKey: taskKey,
          status: 'fallback_sync',
          cacheResults: cacheResults,
          cacheEpoch: cacheEpoch,
          error: error,
        );
      }
    } finally {
      _scheduleWorkerRetirement();
    }
  }

  List<CompiledMarkdownDocument> _cacheCompiledBatchDocuments(
    List<String> preparedContents,
    List<CompiledMarkdownDocument> documents, {
    required String taskKey,
    required String status,
    required bool cacheResults,
    required int cacheEpoch,
    Object? error,
  }) {
    if (preparedContents.length != documents.length) {
      throw StateError(
        'Batch markdown compile returned ${documents.length} documents for '
        '${preparedContents.length} requests.',
      );
    }
    if (_disposed) {
      return documents;
    }

    final cachedDocuments = <CompiledMarkdownDocument>[];
    for (var index = 0; index < preparedContents.length; index += 1) {
      cachedDocuments.add(
        cacheResults && cacheEpoch == _compiledMarkdownCacheEpoch
            ? _compiledMarkdownCache.write(
                preparedContents[index],
                documents[index],
              )
            : documents[index],
      );
    }
    PerformanceProfiler.instance.finishTask(
      taskKey,
      data: {
        'status': status,
        'count': cachedDocuments.length,
        'totalWeight': cachedDocuments.fold<int>(
          0,
          (sum, document) => sum + document.estimatedWeight,
        ),
        if (error != null) 'error': error.toString(),
      },
    );
    return List<CompiledMarkdownDocument>.unmodifiable(cachedDocuments);
  }
}

Map<String, Object?> _compilePreparedMarkdownDocumentWorker(
  Map<String, Object?> payload,
) {
  final preparedContent = (payload['preparedContent'] ?? '') as String;
  return _compilePreparedMarkdownDocument(preparedContent).toMap();
}

List<Map<String, Object?>> _compilePreparedMarkdownDocumentsWorker(
  Map<String, Object?> payload,
) {
  final rawContents =
      payload['preparedContents'] as List<dynamic>? ?? const <dynamic>[];
  final preparedContents = rawContents
      .map((value) => value.toString())
      .toList(growable: false);
  return preparedContents
      .map(
        (preparedContent) => _compilePreparedMarkdownDocument(preparedContent),
      )
      .map((document) => document.toMap())
      .toList(growable: false);
}

List<CompiledMarkdownDocument> _documentsFromBatchMaps(
  List<Map<String, Object?>> maps,
) {
  return maps.map(CompiledMarkdownDocument.fromMap).toList(growable: false);
}

CompiledMarkdownDocument _compilePreparedMarkdownDocument(
  String preparedContent,
) {
  if (preparedContent.trim().isEmpty) {
    return const CompiledMarkdownDocument.empty();
  }

  final latexPreprocessor = LatexPreprocessor();
  final preprocessed = _extractLatexOutsideDetailsTags(
    latexPreprocessor,
    preparedContent,
  );

  final document = md.Document(
    // gitHubWeb with linear-time handling of long unbroken runs; the run guard
    // must stay the first inline syntax.
    extensionSet: conduitGitHubWebExtensionSet,
    blockSyntaxes: const [DetailsBlockSyntax()],
    inlineSyntaxes: [LongAlphanumericRunSyntax(), MentionInlineSyntax()],
    encodeHtml: false,
  );
  final nodes = document.parse(preprocessed);
  final compiledNodes = <CompiledMarkdownNode>[];
  for (var index = 0; index < nodes.length; index += 1) {
    compiledNodes.add(
      _compileNodeFromMarkdownNode(
        nodes[index],
        latexPreprocessor,
        nodeId: 'n$index',
      ),
    );
  }
  return CompiledMarkdownDocument(
    normalizedContent: preparedContent,
    renderTier: _classifyRenderTier(nodes, latexPreprocessor),
    containsCitations: compiledNodes.any(_compiledNodeContainsCitations),
    heavyBlockCount: _countHeavyBlocksInCompiledNodes(compiledNodes),
    blocks: _compileDocumentBlocks(compiledNodes),
    nodes: compiledNodes,
    blockLatexExpressions: latexPreprocessor.blockExpressions,
    inlineLatexExpressions: latexPreprocessor.inlineExpressions,
  );
}

/// A whole `<details ...>` opening tag on one line. The preprocessor has
/// already joined multi-line tags and escaped `<`/`>` inside quoted values.
final _detailsOpeningTagForLatex = RegExp(
  r'<details\b[^>\n]*>',
  caseSensitive: false,
);

/// Extracts LaTeX everywhere except inside `<details>` opening tags.
///
/// Tool-call attributes carry JSON-encoded arguments and results. Their
/// escaped text often looks like LaTeX delimiters (`\[`...`\]`, `$$`), and
/// block extraction wraps its placeholder in blank lines, which split the
/// opening tag so the details parser rendered the whole tool call as a raw
/// wall (issue #677). Attributes are data, never math.
String _extractLatexOutsideDetailsTags(
  LatexPreprocessor latexPreprocessor,
  String content,
) {
  if (!_detailsOpeningTagForLatex.hasMatch(content)) {
    return latexPreprocessor.extract(content);
  }
  return content.splitMapJoin(
    _detailsOpeningTagForLatex,
    onMatch: (match) => match[0]!,
    onNonMatch: latexPreprocessor.extract,
  );
}

CompiledMarkdownNode _compileNodeFromMarkdownNode(
  md.Node node,
  LatexPreprocessor latexPreprocessor, {
  required String nodeId,
}) {
  if (node is md.Text) {
    final inlineSegments = _compileInlineSegments(node.text, latexPreprocessor);
    return CompiledMarkdownText(
      node.text,
      nodeId: nodeId,
      containsLatexPlaceholders: latexPreprocessor.containsPlaceholder(
        node.text,
      ),
      containsCitations: CitationParser.hasCitations(node.text),
      inlineSegments: inlineSegments,
    );
  }
  if (node is md.Element) {
    final codeMetadata = _extractCodeBlockMetadata(node);
    final compiledChildren = _compileMarkdownChildren(
      node.children ?? const <md.Node>[],
      latexPreprocessor,
      parentNodeId: nodeId,
    );
    final attributes = Map<String, String>.from(node.attributes);
    return CompiledMarkdownElement(
      nodeId: nodeId,
      tag: node.tag,
      blockKind: codeMetadata.blockKind,
      language: codeMetadata.language,
      inlinePreview: codeMetadata.inlinePreview,
      detailsData: node.tag == 'details'
          ? _buildCompiledDetailsData(
              attributes: attributes,
              children: compiledChildren,
            )
          : null,
      attributes: attributes,
      children: compiledChildren,
    );
  }
  final inlineSegments = _compileInlineSegments(
    node.textContent,
    latexPreprocessor,
  );
  return CompiledMarkdownText(
    node.textContent,
    nodeId: nodeId,
    containsLatexPlaceholders: latexPreprocessor.containsPlaceholder(
      node.textContent,
    ),
    containsCitations: CitationParser.hasCitations(node.textContent),
    inlineSegments: inlineSegments,
  );
}

List<CompiledMarkdownNode> _compileMarkdownChildren(
  List<md.Node> nodes,
  LatexPreprocessor latexPreprocessor, {
  required String parentNodeId,
}) {
  final compiledChildren = <CompiledMarkdownNode>[];
  for (var index = 0; index < nodes.length; index += 1) {
    compiledChildren.add(
      _compileNodeFromMarkdownNode(
        nodes[index],
        latexPreprocessor,
        nodeId: '$parentNodeId.$index',
      ),
    );
  }
  return List<CompiledMarkdownNode>.unmodifiable(compiledChildren);
}

List<CompiledMarkdownInlineSegment> _compileInlineSegments(
  String text,
  LatexPreprocessor latexPreprocessor,
) {
  if (text.isEmpty) {
    return const <CompiledMarkdownInlineSegment>[];
  }

  final spans = <CompiledMarkdownInlineSegment>[];
  final latexSegments = latexPreprocessor.containsPlaceholder(text)
      ? latexPreprocessor.splitOnPlaceholders(text)
      : <LatexSegment>[LatexSegment.text(text)];

  for (final latexSegment in latexSegments) {
    if (latexSegment.isLatex) {
      spans.add(
        CompiledMarkdownLatexSegment(
          tex: latexSegment.content,
          isBlock: latexSegment.isBlock,
          placeholderLength: latexSegment.placeholderLength,
        ),
      );
      continue;
    }

    final content = latexSegment.content;
    if (content.isEmpty) {
      continue;
    }
    final citationSegments = CitationParser.parse(content);
    if (citationSegments == null || citationSegments.isEmpty) {
      spans.add(CompiledMarkdownTextSegment(content));
      continue;
    }

    for (final citationSegment in citationSegments) {
      if (citationSegment.isText) {
        final textSegment = citationSegment.text ?? '';
        if (textSegment.isNotEmpty) {
          spans.add(CompiledMarkdownTextSegment(textSegment));
        }
        continue;
      }
      final citation = citationSegment.citation;
      if (citation != null && citation.sourceIds.isNotEmpty) {
        spans.add(
          CompiledMarkdownCitationSegment(
            citation.sourceIds,
            rawText: citation.raw,
          ),
        );
      }
    }
  }

  if (spans.length == 1 &&
      spans.first is CompiledMarkdownTextSegment &&
      (spans.first as CompiledMarkdownTextSegment).text == text) {
    return const <CompiledMarkdownInlineSegment>[];
  }

  return List<CompiledMarkdownInlineSegment>.unmodifiable(spans);
}

MarkdownRenderTier _classifyRenderTier(
  List<md.Node> nodes,
  LatexPreprocessor latexPreprocessor,
) {
  if (nodes.isEmpty) {
    return MarkdownRenderTier.plainText;
  }
  if (nodes.length != 1) {
    return MarkdownRenderTier.blocks;
  }

  final node = nodes.first;
  if (node is md.Text) {
    return _isPlainRenderText(node.text, latexPreprocessor)
        ? MarkdownRenderTier.plainText
        : MarkdownRenderTier.richText;
  }

  if (node is! md.Element || node.tag != 'p') {
    return MarkdownRenderTier.blocks;
  }

  final children = node.children ?? const <md.Node>[];
  if (_isPlainInlineNodes(children, latexPreprocessor)) {
    return MarkdownRenderTier.plainText;
  }
  if (_isInlineCompatibleNodes(children)) {
    return MarkdownRenderTier.richText;
  }
  return MarkdownRenderTier.blocks;
}

bool _isPlainInlineNodes(
  List<md.Node> nodes,
  LatexPreprocessor latexPreprocessor,
) {
  if (nodes.length != 1) {
    return false;
  }
  final node = nodes.first;
  return node is md.Text && _isPlainRenderText(node.text, latexPreprocessor);
}

bool _isPlainRenderText(String text, LatexPreprocessor latexPreprocessor) {
  return !latexPreprocessor.containsPlaceholder(text) &&
      !CitationParser.hasCitations(text);
}

bool _isInlineCompatibleNodes(List<md.Node> nodes) {
  for (final node in nodes) {
    if (node is md.Text) {
      continue;
    }
    if (node is! md.Element) {
      return false;
    }
    if (!_isInlineCompatibleElement(node)) {
      return false;
    }
  }
  return true;
}

bool _isInlineCompatibleElement(md.Element element) {
  switch (element.tag) {
    case 'strong':
    case 'em':
    case 'del':
    case 'code':
    case 'a':
    case 'mention':
    case 'br':
      return _isInlineCompatibleNodes(element.children ?? const <md.Node>[]);
    default:
      return false;
  }
}

bool _compiledNodeContainsCitations(CompiledMarkdownNode node) {
  if (node is CompiledMarkdownText) {
    return node.containsCitations;
  }
  if (node is! CompiledMarkdownElement) {
    return false;
  }
  return node.children.any(_compiledNodeContainsCitations);
}

int _countHeavyBlocksInCompiledNodes(List<CompiledMarkdownNode> nodes) {
  var heavyBlockCount = 0;
  for (final node in nodes) {
    heavyBlockCount += _countHeavyBlocksInCompiledNode(node);
  }
  return heavyBlockCount;
}

int _countHeavyBlocksInCompiledNode(CompiledMarkdownNode node) {
  if (node is! CompiledMarkdownElement) {
    return 0;
  }

  var count = node.isHeavyBlock ? 1 : 0;
  for (final child in node.children) {
    count += _countHeavyBlocksInCompiledNode(child);
  }
  return count;
}

List<CompiledMarkdownBlock> _compileDocumentBlocks(
  List<CompiledMarkdownNode> nodes,
) {
  final blocks = <CompiledMarkdownBlock>[];
  var index = 0;
  while (index < nodes.length) {
    final detailBlock = _tryBuildCompiledDetailsBlock(nodes[index]);
    if (detailBlock == null) {
      blocks.add(
        CompiledMarkdownNodeBlock.fromNode(
          blockId: nodes[index].nodeId.isEmpty
              ? 'node:$index'
              : nodes[index].nodeId,
          node: nodes[index],
        ),
      );
      index += 1;
      continue;
    }

    final shouldGroup = _groupableCompiledDetailTypes.contains(
      detailBlock.type,
    );
    if (!shouldGroup) {
      blocks.add(detailBlock);
      index += 1;
      continue;
    }

    final groupedItems = <CompiledMarkdownDetailsBlock>[detailBlock];
    var lookahead = index + 1;
    while (lookahead < nodes.length) {
      final nextDetailBlock = _tryBuildCompiledDetailsBlock(nodes[lookahead]);
      if (nextDetailBlock == null || nextDetailBlock.type != detailBlock.type) {
        break;
      }
      groupedItems.add(nextDetailBlock);
      lookahead += 1;
    }

    if (groupedItems.length == 1) {
      blocks.add(detailBlock);
    } else {
      blocks.add(
        CompiledMarkdownDetailsGroup(
          blockId:
              'group:${groupedItems.first.blockId}:${groupedItems.first.type}',
          items: groupedItems,
        ),
      );
    }
    index = lookahead;
  }
  return List<CompiledMarkdownBlock>.unmodifiable(blocks);
}

CompiledMarkdownDetailsBlock? _tryBuildCompiledDetailsBlock(
  CompiledMarkdownNode node,
) {
  if (node is! CompiledMarkdownElement || node.tag != 'details') {
    return null;
  }
  return _buildCompiledDetailsBlock(node);
}

CompiledMarkdownDetailsBlock _buildCompiledDetailsBlock(
  CompiledMarkdownElement element,
) {
  assert(
    element.detailsData != null,
    'Expected details elements to carry compiled details metadata.',
  );
  return CompiledMarkdownDetailsBlock(
    blockId: element.nodeId.isEmpty ? 'details' : element.nodeId,
    detailsData: element.detailsData!,
  );
}

CompiledMarkdownDetailsData _buildCompiledDetailsData({
  required Map<String, String> attributes,
  required List<CompiledMarkdownNode> children,
}) {
  var summaryText = '';
  var bodyStartIndex = 0;

  if (children.isNotEmpty) {
    final firstChild = children.first;
    if (firstChild is CompiledMarkdownElement && firstChild.tag == 'summary') {
      summaryText = firstChild.textContent.trim();
      bodyStartIndex = 1;
    }
  }

  final bodyMarkdown = _decodeDetailAttribute(attributes['body_markdown']);
  final type = attributes['type']?.trim() ?? '';
  final name = _decodeDetailAttribute(attributes['name']).trim();
  final done = attributes['done'];
  final status = attributes['status'];
  final terminalTool =
      type == 'tool_calls' &&
      (status == 'failed' || status == 'incomplete' || status == 'rejected');
  final isDone = done == 'true' || terminalTool;
  final isPending =
      !isDone && (done != null || (type == 'tool_calls' && status != null));
  final rawDuration = attributes['duration']?.trim() ?? '';
  final durationSeconds =
      int.tryParse(rawDuration.isEmpty ? '0' : rawDuration) ?? 0;

  return CompiledMarkdownDetailsData(
    summaryText: summaryText,
    bodyMarkdown: bodyMarkdown,
    bodyStartIndex: bodyStartIndex,
    hasBody: bodyMarkdown.trim().isNotEmpty,
    kind: _detailsKindForType(type),
    type: type,
    name: name,
    status: attributes['status'],
    isDone: isDone,
    isPending: isPending,
    durationSeconds: durationSeconds,
    hasDuration: rawDuration.isNotEmpty,
    toolCallData: type == 'tool_calls'
        ? _compileToolCallData(attributes)
        : null,
  );
}

CompiledMarkdownDetailsKind _detailsKindForType(String type) {
  return switch (type) {
    'tool_calls' => CompiledMarkdownDetailsKind.toolCall,
    'reasoning' => CompiledMarkdownDetailsKind.reasoning,
    'code_interpreter' => CompiledMarkdownDetailsKind.codeInterpreter,
    _ => CompiledMarkdownDetailsKind.generic,
  };
}

CompiledMarkdownToolCallData _compileToolCallData(
  Map<String, String> attributes,
) {
  final argumentsText = _decodeDetailAttribute(attributes['arguments']);
  final resultText = _decodeDetailAttribute(attributes['result']);
  final parsedArguments = _parseDetailJsonString(argumentsText);
  final parsedResult = _parseDetailJsonString(resultText);
  final rawFiles = _parseDetailJsonString(
    _decodeDetailAttribute(attributes['files']),
  );
  final rawEmbeds = _parseDetailJsonString(
    _decodeDetailAttribute(attributes['embeds']),
  );

  final argumentEntries = parsedArguments is Map
      ? parsedArguments.entries
            .map(
              (entry) => CompiledMarkdownToolCallArgumentEntry(
                label: entry.key.toString(),
                value: _stringifyDetailValue(entry.value),
              ),
            )
            .toList(growable: false)
      : const <CompiledMarkdownToolCallArgumentEntry>[];

  final argumentsCode = argumentsText.isEmpty || parsedArguments is Map
      ? ''
      : _formatDetailJsonString(argumentsText);

  final resultPartsText = _toolResultPartsText(
    parsedResult,
    structuredOpenWebUi: attributes.containsKey('status'),
  );
  final resultCode =
      resultPartsText == null && (parsedResult is Map || parsedResult is List)
      ? const JsonEncoder.withIndent('  ').convert(parsedResult)
      : '';
  final resultDisplayText = resultText.isEmpty || resultCode.isNotEmpty
      ? ''
      : resultPartsText ?? _stringifyDetailValue(parsedResult);

  final embeds = normalizeEmbedList(rawEmbeds)
      .map(extractEmbedSource)
      .whereType<String>()
      .where((value) => value.isNotEmpty)
      .toList(growable: false);

  final imageUrls = _extractToolCallImageUrls(rawFiles);

  return CompiledMarkdownToolCallData(
    argumentsText: argumentsText,
    resultText: resultText,
    argumentEntries: argumentEntries,
    argumentsCode: argumentsCode,
    resultCode: resultCode,
    resultDisplayText: resultDisplayText,
    isError:
        attributes['status'] == 'failed' ||
        _isToolResultError(resultPartsText ?? parsedResult),
    embedSources: embeds,
    mcpApps: [
      for (final embed in normalizeEmbedList(rawEmbeds))
        if (isMcpAppEmbed(embed)) embed.cast<String, Object?>(),
    ],
    imageUrls: imageUrls,
    runningLabel: _decodeDetailAttribute(attributes['running_label']).trim(),
    completedLabel: _decodeDetailAttribute(attributes['display_label']).trim(),
  );
}

// Matches ToolCallDisplay.svelte's result-error detection after attribute decoding.
bool _isToolResultError(Object? result) {
  if (result is String) {
    final text = result.trim().toLowerCase();
    if (text.startsWith('error:') ||
        text.startsWith('exception:') ||
        text.startsWith('traceback') ||
        text.startsWith('http error!')) {
      return true;
    }
    result = _parseDetailJsonString(result);
  }
  if (result is! Map) return false;
  bool hasValue(Object? value) =>
      value is String ? value.trim().isNotEmpty : value is Map || value is List;
  if (hasValue(result['error'])) return true;
  final status = result['status']?.toString().trim().toLowerCase();
  if (status == 'error' || status == 'failed') return true;
  return (result['success'] == false || result['ok'] == false) &&
      hasValue(result['message']);
}

const Set<String> _toolResultTextPartTypes = {
  'input_text',
  'output_text',
  'text',
};

/// The text of a tool result that is a list of content parts, as Open WebUI's
/// `getToolResultText` shows a `function_call_output`: image parts are
/// skipped and the other parts' text is concatenated with nothing between.
/// Null for any other shape, which keeps its JSON view.
String? _toolResultPartsText(
  Object? result, {
  required bool structuredOpenWebUi,
}) {
  if (result is! List) return null;
  if (result.isEmpty) return structuredOpenWebUi ? '' : null;
  final text = StringBuffer();
  var hasTextPart = false;
  for (final part in result) {
    if (part is! Map) {
      if (structuredOpenWebUi) continue;
      return null;
    }
    final type = part['type'];
    if (type == 'input_image') continue;
    if (!structuredOpenWebUi &&
        !part.containsKey('text') &&
        !_toolResultTextPartTypes.contains(type)) {
      return null;
    }
    final value = part['text'];
    if (value is String) {
      text.write(value);
    } else if (value is num || value is bool) {
      text.write(value.toString());
    } else if (value != null) {
      return null;
    }
    hasTextPart = true;
  }
  return hasTextPart || structuredOpenWebUi ? text.toString() : null;
}

String _decodeDetailAttribute(String? input) {
  if (input == null || input.isEmpty) {
    return '';
  }
  return _detailsAttributeUnescape.convert(input);
}

Object? _parseDetailJsonString(String input) {
  if (input.isEmpty) {
    return '';
  }
  try {
    final decoded = json.decode(input);
    if (decoded is String && decoded != input) {
      return _parseDetailJsonString(decoded);
    }
    return decoded;
  } catch (_) {
    return input;
  }
}

String _stringifyDetailValue(Object? value) {
  if (value == null) {
    return '';
  }
  if (value is String) {
    return value;
  }
  try {
    return const JsonEncoder.withIndent('  ').convert(value);
  } catch (_) {
    return value.toString();
  }
}

String _formatDetailJsonString(String raw) {
  final parsed = _parseDetailJsonString(raw);
  if (parsed is String) {
    return parsed;
  }
  try {
    return const JsonEncoder.withIndent('  ').convert(parsed);
  } catch (_) {
    return raw;
  }
}

List<String> _extractToolCallImageUrls(Object? rawFiles) {
  if (rawFiles is! List) {
    return const <String>[];
  }

  final imageUrls = <String>[];
  for (final entry in rawFiles) {
    final uri = _tryToolCallImageUri(entry);
    if (uri != null) {
      imageUrls.add(uri.toString());
    }
  }
  return List<String>.unmodifiable(imageUrls);
}

Uri? _tryToolCallImageUri(Object? value) {
  if (value is String) {
    // Open WebUI's own file paths are joined to the server when rendered.
    if (!value.startsWith('data:image/') &&
        !value.startsWith('http://') &&
        !value.startsWith('https://') &&
        !value.startsWith('/api/v1/files/')) {
      return null;
    }
    return Uri.tryParse(value);
  }

  if (value is Map) {
    final type = value['type']?.toString();
    final contentType = value['content_type']?.toString() ?? '';
    final url = value['url']?.toString();
    final isImage = type == 'image' || contentType.startsWith('image/');
    if (!isImage || url == null || url.isEmpty) {
      return null;
    }
    return Uri.tryParse(url);
  }

  return null;
}

({CompiledMarkdownBlockKind blockKind, String language, bool inlinePreview})
_extractCodeBlockMetadata(md.Element element) {
  if (element.tag != 'pre') {
    return (
      blockKind: CompiledMarkdownBlockKind.none,
      language: '',
      inlinePreview: false,
    );
  }

  final codeElement = _extractCodeChild(element);
  final language = _extractLanguage(codeElement) ?? '';
  final code = (codeElement ?? element).textContent;
  if (language == 'mermaid') {
    return (
      blockKind: CompiledMarkdownBlockKind.mermaid,
      language: language,
      inlinePreview: false,
    );
  }
  if (language == 'html' && _containsChartJs(code)) {
    return (
      blockKind: CompiledMarkdownBlockKind.chartJs,
      language: language,
      inlinePreview: false,
    );
  }

  final previewable = _isPreviewableCodeBlock(language, code);
  return (
    blockKind: previewable
        ? CompiledMarkdownBlockKind.previewableCode
        : CompiledMarkdownBlockKind.code,
    language: language,
    inlinePreview: previewable && _shouldInlinePreviewCodeBlock(language, code),
  );
}

md.Element? _extractCodeChild(md.Element pre) {
  for (final child in pre.children ?? const <md.Node>[]) {
    if (child is md.Element && child.tag == 'code') {
      return child;
    }
  }
  return null;
}

String? _extractLanguage(md.Element? code) {
  if (code == null) {
    return null;
  }
  final cls = code.attributes['class'] ?? '';
  if (!cls.startsWith('language-')) {
    return null;
  }
  return cls.substring('language-'.length);
}

bool _containsChartJs(String html) {
  return html.contains('new Chart(') || html.contains('Chart.');
}

bool _isPreviewableCodeBlock(String language, String code) {
  final normalized = language.trim().toLowerCase();
  return normalized == 'html' ||
      normalized == 'svg' ||
      (normalized == 'xml' && code.contains('<svg'));
}

bool _shouldInlinePreviewCodeBlock(String language, String code) {
  final normalized = language.trim().toLowerCase();
  return normalized == 'svg' || (normalized == 'xml' && code.contains('<svg'));
}

({Object error, StackTrace stackTrace}) _parseBackgroundIsolateError(
  String prefix,
  dynamic message,
) {
  if (message is List<dynamic> && message.isNotEmpty) {
    final rawStackTrace = message.length > 1
        ? (message[1]?.toString() ?? '')
        : '';
    return (
      error: StateError('$prefix: ${message.first}'),
      stackTrace: rawStackTrace.isEmpty
          ? StackTrace.empty
          : StackTrace.fromString(rawStackTrace),
    );
  }

  return (error: StateError('$prefix: $message'), stackTrace: StackTrace.empty);
}

class _MarkdownCompilerBackend {
  Isolate? _isolate;
  ReceivePort? _receivePort;
  ReceivePort? _errorPort;
  ReceivePort? _exitPort;
  SendPort? _sendPort;
  Future<SendPort>? _startupFuture;
  Completer<SendPort>? _startupHandshake;
  final Map<int, Completer<Map<String, Object?>>> _pendingSingle =
      <int, Completer<Map<String, Object?>>>{};
  final Map<int, Completer<List<Map<String, Object?>>>> _pendingBatch =
      <int, Completer<List<Map<String, Object?>>>>{};
  int _requestCounter = 0;
  bool _disposed = false;

  Future<Map<String, Object?>> compilePrepared(String preparedContent) async {
    final sendPort = await _ensureStarted();
    if (_disposed) {
      throw StateError('Markdown compiler backend disposed');
    }

    final requestId = ++_requestCounter;
    final completer = Completer<Map<String, Object?>>();
    _pendingSingle[requestId] = completer;
    sendPort.send(<String, Object?>{
      'id': requestId,
      'preparedContent': preparedContent,
    });
    return completer.future;
  }

  Future<List<Map<String, Object?>>> compilePreparedBatch(
    List<String> preparedContents,
  ) async {
    final sendPort = await _ensureStarted();
    if (_disposed) {
      throw StateError('Markdown compiler backend disposed');
    }

    final requestId = ++_requestCounter;
    final completer = Completer<List<Map<String, Object?>>>();
    _pendingBatch[requestId] = completer;
    sendPort.send(<String, Object?>{
      'id': requestId,
      'preparedContents': preparedContents,
    });
    return completer.future;
  }

  Future<SendPort> _ensureStarted() {
    if (_disposed) {
      return Future<SendPort>.error(
        StateError('Markdown compiler backend disposed'),
      );
    }
    final existing = _sendPort;
    if (existing != null) {
      return SynchronousFuture(existing);
    }
    final startup = _startupFuture;
    if (startup != null) {
      return startup;
    }
    final future = _spawnIsolate();
    _startupFuture = future;
    return future;
  }

  Future<SendPort> _spawnIsolate() async {
    final receivePort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    _receivePort = receivePort;
    _errorPort = errorPort;
    _exitPort = exitPort;
    final completer = Completer<SendPort>();
    // A failed spawn or dispose() can fail the handshake before anything
    // awaits it; that is not an uncaught error.
    completer.future.ignore();
    _startupHandshake = completer;

    receivePort.listen((dynamic message) {
      if (message is SendPort) {
        if (!completer.isCompleted) {
          _sendPort = message;
          completer.complete(message);
        }
        return;
      }
      _handleResponse(message);
    });
    errorPort.listen((dynamic message) {
      final isolateError = _parseBackgroundIsolateError(
        'Markdown compiler isolate crashed',
        message,
      );
      if (!completer.isCompleted) {
        completer.completeError(isolateError.error, isolateError.stackTrace);
      }
      _handleUnexpectedShutdown(
        error: isolateError.error,
        stackTrace: isolateError.stackTrace,
      );
    });
    exitPort.listen((dynamic _) {
      final error = StateError('Markdown compiler isolate exited unexpectedly');
      if (!completer.isCompleted) {
        completer.completeError(error, StackTrace.empty);
      }
      _handleUnexpectedShutdown(error: error, stackTrace: StackTrace.empty);
    });

    try {
      final isolate = await Isolate.spawn<SendPort>(
        _markdownCompilerIsolateMain,
        receivePort.sendPort,
        debugName: 'markdown_compiler',
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
      );
      if (_disposed) {
        // Disposed while spawning: its ports are closed, so it could
        // never answer, and nothing else would stop it.
        isolate.kill(priority: Isolate.immediate);
        throw StateError('Markdown compiler backend disposed');
      }
      _isolate = isolate;
      return await completer.future.timeout(const Duration(seconds: 5));
    } catch (error, stackTrace) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
      _resetIsolateState(killIsolate: true);
      rethrow;
    } finally {
      _startupFuture = null;
      if (identical(_startupHandshake, completer)) {
        _startupHandshake = null;
      }
    }
  }

  void _handleResponse(dynamic message) {
    if (message is! Map) {
      return;
    }
    final typed = message.cast<Object?, Object?>();
    final requestId = typed['id'];
    if (requestId is! int) {
      return;
    }

    final error = typed['error'];
    if (error != null) {
      final stackTrace = StackTrace.fromString(
        (typed['stackTrace'] ?? '').toString(),
      );
      _completeRequestError(requestId, Exception(error.toString()), stackTrace);
      return;
    }

    final result = typed['result'];
    if (result is Map<Object?, Object?>) {
      final completer = _pendingSingle.remove(requestId);
      if (completer != null && !completer.isCompleted) {
        completer.complete(result.cast<String, Object?>());
      }
      return;
    }
    if (result is List<dynamic>) {
      final completer = _pendingBatch.remove(requestId);
      if (completer == null || completer.isCompleted) {
        return;
      }
      final typedResults = result
          .cast<Map<Object?, Object?>>()
          .map((entry) => entry.cast<String, Object?>())
          .toList(growable: false);
      completer.complete(typedResults);
      return;
    }

    final invalidResponseError = StateError(
      'Invalid markdown compiler response: $message',
    );
    _completeRequestError(requestId, invalidResponseError, StackTrace.empty);
  }

  void _completeRequestError(
    int requestId,
    Object error,
    StackTrace stackTrace,
  ) {
    final singleCompleter = _pendingSingle.remove(requestId);
    if (singleCompleter != null && !singleCompleter.isCompleted) {
      singleCompleter.completeError(error, stackTrace);
    }
    final batchCompleter = _pendingBatch.remove(requestId);
    if (batchCompleter != null && !batchCompleter.isCompleted) {
      batchCompleter.completeError(error, stackTrace);
    }
  }

  void _handleUnexpectedShutdown({
    required Object error,
    required StackTrace stackTrace,
  }) {
    if (_disposed || !_hasActiveIsolateState) {
      return;
    }
    _resetIsolateState(killIsolate: true);
    _failPendingRequests(error, stackTrace);
  }

  void _failPendingRequests(Object error, StackTrace stackTrace) {
    final pendingSingle = List<Completer<Map<String, Object?>>>.from(
      _pendingSingle.values,
    );
    final pendingBatch = List<Completer<List<Map<String, Object?>>>>.from(
      _pendingBatch.values,
    );
    _pendingSingle.clear();
    _pendingBatch.clear();
    for (final completer in pendingSingle) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    }
    for (final completer in pendingBatch) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    }
  }

  bool get _hasActiveIsolateState =>
      _isolate != null ||
      _receivePort != null ||
      _errorPort != null ||
      _exitPort != null ||
      _sendPort != null;

  bool get isRunning => _hasActiveIsolateState;

  bool retireIfIdle() {
    if (_disposed ||
        _startupFuture != null ||
        _pendingSingle.isNotEmpty ||
        _pendingBatch.isNotEmpty) {
      return false;
    }
    _resetIsolateState(killIsolate: true);
    return true;
  }

  void _resetIsolateState({required bool killIsolate}) {
    _receivePort?.close();
    _receivePort = null;
    _errorPort?.close();
    _errorPort = null;
    _exitPort?.close();
    _exitPort = null;
    _sendPort = null;
    final isolate = _isolate;
    _isolate = null;
    _startupFuture = null;
    if (killIsolate) {
      isolate?.kill(priority: Isolate.immediate);
    }
  }

  void dispose() {
    _disposed = true;
    final error = StateError('Markdown compiler backend disposed');
    // Closing the ports below means the isolate's port can never arrive,
    // so a startup still waiting for it ends now, not at its timeout.
    final handshake = _startupHandshake;
    if (handshake != null && !handshake.isCompleted) {
      handshake.completeError(error, StackTrace.empty);
    }
    _failPendingRequests(error, StackTrace.empty);
    _resetIsolateState(killIsolate: true);
  }
}

class _MarkdownPrepareBackend {
  Isolate? _isolate;
  ReceivePort? _receivePort;
  ReceivePort? _errorPort;
  ReceivePort? _exitPort;
  SendPort? _sendPort;
  Future<SendPort>? _startupFuture;
  Completer<SendPort>? _startupHandshake;
  final Map<int, Completer<String>> _pendingPrepared =
      <int, Completer<String>>{};
  final Map<int, Completer<MarkdownPreparationPatch>> _pendingStreaming =
      <int, Completer<MarkdownPreparationPatch>>{};
  final Map<int, Completer<bool>> _pendingRelease = <int, Completer<bool>>{};
  int _requestCounter = 0;
  bool _disposed = false;

  Future<String> prepareContent(
    String content, {
    required bool streaming,
  }) async {
    final sendPort = await _ensureStarted();
    if (_disposed) {
      throw StateError('Markdown prepare backend disposed');
    }

    final requestId = ++_requestCounter;
    final completer = Completer<String>();
    _pendingPrepared[requestId] = completer;
    sendPort.send(<String, Object?>{
      'op': 'prepareFull',
      'id': requestId,
      'content': content,
      'streaming': streaming,
    });
    return completer.future;
  }

  Future<MarkdownPreparationPatch> prepareStreamingContent(
    MarkdownPreparationRequest request,
  ) async {
    final sendPort = await _ensureStarted();
    if (_disposed) {
      throw StateError('Markdown prepare backend disposed');
    }

    final requestId = ++_requestCounter;
    final completer = Completer<MarkdownPreparationPatch>();
    _pendingStreaming[requestId] = completer;
    sendPort.send(<String, Object?>{
      'op': 'prepareStreaming',
      'id': requestId,
      'request': request.toMap(),
    });
    return completer.future;
  }

  Future<bool> releaseSession(String sessionId) async {
    final sendPort = await _ensureStarted();
    if (_disposed) {
      throw StateError('Markdown prepare backend disposed');
    }

    final requestId = ++_requestCounter;
    final completer = Completer<bool>();
    _pendingRelease[requestId] = completer;
    sendPort.send(<String, Object?>{
      'op': 'release',
      'id': requestId,
      'sessionId': sessionId,
    });
    return completer.future;
  }

  Future<SendPort> _ensureStarted() {
    if (_disposed) {
      return Future<SendPort>.error(
        StateError('Markdown prepare backend disposed'),
      );
    }
    final existing = _sendPort;
    if (existing != null) {
      return SynchronousFuture(existing);
    }
    final startup = _startupFuture;
    if (startup != null) {
      return startup;
    }
    final future = _spawnIsolate();
    _startupFuture = future;
    return future;
  }

  Future<SendPort> _spawnIsolate() async {
    final receivePort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    _receivePort = receivePort;
    _errorPort = errorPort;
    _exitPort = exitPort;
    final completer = Completer<SendPort>();
    // A failed spawn or dispose() can fail the handshake before anything
    // awaits it; that is not an uncaught error.
    completer.future.ignore();
    _startupHandshake = completer;

    receivePort.listen((dynamic message) {
      if (message is SendPort) {
        if (!completer.isCompleted) {
          _sendPort = message;
          completer.complete(message);
        }
        return;
      }
      _handleResponse(message);
    });
    errorPort.listen((dynamic message) {
      final isolateError = _parseBackgroundIsolateError(
        'Markdown prepare isolate crashed',
        message,
      );
      if (!completer.isCompleted) {
        completer.completeError(isolateError.error, isolateError.stackTrace);
      }
      _handleUnexpectedShutdown(
        error: isolateError.error,
        stackTrace: isolateError.stackTrace,
      );
    });
    exitPort.listen((dynamic _) {
      final error = StateError('Markdown prepare isolate exited unexpectedly');
      if (!completer.isCompleted) {
        completer.completeError(error, StackTrace.empty);
      }
      _handleUnexpectedShutdown(error: error, stackTrace: StackTrace.empty);
    });

    try {
      final isolate = await Isolate.spawn<SendPort>(
        _markdownPrepareIsolateMain,
        receivePort.sendPort,
        debugName: 'markdown_prepare',
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
      );
      if (_disposed) {
        // Disposed while spawning: its ports are closed, so it could
        // never answer, and nothing else would stop it.
        isolate.kill(priority: Isolate.immediate);
        throw StateError('Markdown prepare backend disposed');
      }
      _isolate = isolate;
      return await completer.future.timeout(const Duration(seconds: 5));
    } catch (error, stackTrace) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
      _resetIsolateState(killIsolate: true);
      rethrow;
    } finally {
      _startupFuture = null;
      if (identical(_startupHandshake, completer)) {
        _startupHandshake = null;
      }
    }
  }

  void _handleResponse(dynamic message) {
    if (message is! Map) {
      return;
    }
    final typed = message.cast<Object?, Object?>();
    final requestId = typed['id'];
    if (requestId is! int) {
      return;
    }

    final error = typed['error'];
    if (error != null) {
      final stackTrace = StackTrace.fromString(
        (typed['stackTrace'] ?? '').toString(),
      );
      _completeRequestError(requestId, Exception(error.toString()), stackTrace);
      return;
    }

    final result = typed['result'];
    if (result is String) {
      final completer = _pendingPrepared.remove(requestId);
      if (completer != null && !completer.isCompleted) {
        completer.complete(result);
      }
      return;
    }
    if (result is Map<Object?, Object?>) {
      final completer = _pendingStreaming.remove(requestId);
      if (completer != null && !completer.isCompleted) {
        completer.complete(MarkdownPreparationPatch.fromMap(result));
      }
      return;
    }
    if (result is bool) {
      final completer = _pendingRelease.remove(requestId);
      if (completer != null && !completer.isCompleted) {
        completer.complete(result);
      }
      return;
    }

    final invalidResponseError = StateError(
      'Invalid markdown prepare response: $message',
    );
    _completeRequestError(requestId, invalidResponseError, StackTrace.empty);
  }

  void _completeRequestError(
    int requestId,
    Object error,
    StackTrace stackTrace,
  ) {
    final preparedCompleter = _pendingPrepared.remove(requestId);
    if (preparedCompleter != null && !preparedCompleter.isCompleted) {
      preparedCompleter.completeError(error, stackTrace);
    }
    final streamingCompleter = _pendingStreaming.remove(requestId);
    if (streamingCompleter != null && !streamingCompleter.isCompleted) {
      streamingCompleter.completeError(error, stackTrace);
    }
    final releaseCompleter = _pendingRelease.remove(requestId);
    if (releaseCompleter != null && !releaseCompleter.isCompleted) {
      releaseCompleter.completeError(error, stackTrace);
    }
  }

  void _handleUnexpectedShutdown({
    required Object error,
    required StackTrace stackTrace,
  }) {
    if (_disposed || !_hasActiveIsolateState) {
      return;
    }
    _resetIsolateState(killIsolate: true);
    _failPendingRequests(error, stackTrace);
  }

  void _failPendingRequests(Object error, StackTrace stackTrace) {
    final pendingPrepared = List<Completer<String>>.from(
      _pendingPrepared.values,
    );
    final pendingStreaming = List<Completer<MarkdownPreparationPatch>>.from(
      _pendingStreaming.values,
    );
    final pendingRelease = List<Completer<bool>>.from(_pendingRelease.values);
    _pendingPrepared.clear();
    _pendingStreaming.clear();
    _pendingRelease.clear();
    for (final completer in <Completer<Object?>>[
      ...pendingPrepared,
      ...pendingStreaming,
      ...pendingRelease,
    ]) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    }
  }

  bool get _hasActiveIsolateState =>
      _isolate != null ||
      _receivePort != null ||
      _errorPort != null ||
      _exitPort != null ||
      _sendPort != null;

  bool get isRunning => _hasActiveIsolateState;

  bool retireIfIdle() {
    if (_disposed ||
        _startupFuture != null ||
        _pendingPrepared.isNotEmpty ||
        _pendingStreaming.isNotEmpty ||
        _pendingRelease.isNotEmpty) {
      return false;
    }
    _resetIsolateState(killIsolate: true);
    return true;
  }

  void _resetIsolateState({required bool killIsolate}) {
    _receivePort?.close();
    _receivePort = null;
    _errorPort?.close();
    _errorPort = null;
    _exitPort?.close();
    _exitPort = null;
    _sendPort = null;
    final isolate = _isolate;
    _isolate = null;
    _startupFuture = null;
    if (killIsolate) {
      isolate?.kill(priority: Isolate.immediate);
    }
  }

  void dispose() {
    _disposed = true;
    final error = StateError('Markdown prepare backend disposed');
    // Closing the ports below means the isolate's port can never arrive,
    // so a startup still waiting for it ends now, not at its timeout.
    final handshake = _startupHandshake;
    if (handshake != null && !handshake.isCompleted) {
      handshake.completeError(error, StackTrace.empty);
    }
    _failPendingRequests(error, StackTrace.empty);
    _resetIsolateState(killIsolate: true);
  }
}

@pragma('vm:entry-point')
void _markdownCompilerIsolateMain(SendPort mainSendPort) {
  final receivePort = ReceivePort();
  mainSendPort.send(receivePort.sendPort);

  receivePort.listen((dynamic message) {
    if (message is! Map) {
      return;
    }
    final typed = message.cast<Object?, Object?>();
    final requestId = typed['id'];
    if (requestId is! int) {
      return;
    }
    try {
      final rawPreparedContents =
          typed['preparedContents'] as List<dynamic>? ?? const <dynamic>[];
      if (rawPreparedContents.isNotEmpty) {
        final preparedContents = rawPreparedContents
            .map((value) => value.toString())
            .toList(growable: false);
        final result = preparedContents
            .map(_compilePreparedMarkdownDocument)
            .map((document) => document.toMap())
            .toList(growable: false);
        mainSendPort.send(<String, Object?>{'id': requestId, 'result': result});
        return;
      }

      final preparedContent = (typed['preparedContent'] ?? '') as String;
      final result = _compilePreparedMarkdownDocument(preparedContent).toMap();
      mainSendPort.send(<String, Object?>{'id': requestId, 'result': result});
    } catch (error, stackTrace) {
      mainSendPort.send(<String, Object?>{
        'id': requestId,
        'error': error.toString(),
        'stackTrace': stackTrace.toString(),
      });
    }
  });
}

@pragma('vm:entry-point')
void _markdownPrepareIsolateMain(SendPort mainSendPort) {
  final receivePort = ReceivePort();
  final streamingEngine = StreamingMarkdownPreparationEngine();
  mainSendPort.send(receivePort.sendPort);

  receivePort.listen((dynamic message) {
    if (message is! Map) {
      return;
    }
    final typed = message.cast<Object?, Object?>();
    final requestId = typed['id'];
    if (requestId is! int) {
      return;
    }
    try {
      final operation = (typed['op'] ?? 'prepareFull').toString();
      switch (operation) {
        case 'prepareStreaming':
          final rawRequest = typed['request'];
          if (rawRequest is! Map<Object?, Object?>) {
            throw StateError('Missing streaming preparation request');
          }
          final request = MarkdownPreparationRequest.fromMap(rawRequest);
          final result = streamingEngine.prepare(request).toMap();
          mainSendPort.send(<String, Object?>{
            'id': requestId,
            'result': result,
          });
        case 'release':
          final sessionId = (typed['sessionId'] ?? '').toString();
          final released = streamingEngine.release(sessionId);
          mainSendPort.send(<String, Object?>{
            'id': requestId,
            'result': released,
          });
        case 'prepareFull':
          final content = (typed['content'] ?? '') as String;
          final streaming = typed['streaming'] == true;
          final result = prepareMarkdownContent(content, streaming: streaming);
          mainSendPort.send(<String, Object?>{
            'id': requestId,
            'result': result,
          });
        default:
          throw StateError('Unknown markdown prepare operation: $operation');
      }
    } catch (error, stackTrace) {
      mainSendPort.send(<String, Object?>{
        'id': requestId,
        'error': error.toString(),
        'stackTrace': stackTrace.toString(),
      });
    }
  });
}

class _CompiledMarkdownCache {
  // Sized to cover a loaded transcript window rather than one screenful: a
  // fling back through history that outruns the cache re-runs a synchronous
  // compile per evicted row. Weight approximates characters + node counts, so
  // 4 MB of budget is a few MB of real heap — released on memory pressure.
  static const int _maxEntries = 256;
  static const int _maxWeight = 4194304;

  final LinkedHashMap<String, CompiledMarkdownDocument> _entries =
      LinkedHashMap<String, CompiledMarkdownDocument>();
  int _currentWeight = 0;

  bool contains(String preparedContent) =>
      _entries.containsKey(preparedContent);

  CompiledMarkdownDocument? read(String preparedContent) {
    final cached = _entries.remove(preparedContent);
    if (cached == null) {
      return null;
    }
    _entries[preparedContent] = cached;
    return cached;
  }

  CompiledMarkdownDocument write(
    String preparedContent,
    CompiledMarkdownDocument document,
  ) {
    final previous = _entries.remove(preparedContent);
    if (previous != null) {
      _currentWeight -= _entryWeight(previous);
    }

    _entries[preparedContent] = document;
    _currentWeight += _entryWeight(document);
    _evictIfNeeded();
    return document;
  }

  void clear() {
    _entries.clear();
    _currentWeight = 0;
  }

  int get length => _entries.length;

  List<String> get keys => List<String>.unmodifiable(_entries.keys);

  int _entryWeight(CompiledMarkdownDocument document) =>
      document.estimatedWeight;

  void _evictIfNeeded() {
    while (_entries.length > _maxEntries || _currentWeight > _maxWeight) {
      final firstKey = _entries.keys.first;
      final removed = _entries.remove(firstKey);
      if (removed == null) {
        continue;
      }
      _currentWeight -= _entryWeight(removed);
    }
  }
}
