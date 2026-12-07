import 'dart:async';
import 'dart:isolate';

import 'package:collection/collection.dart' show ListEquality;
import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart';
import 'package:conduit_core/models/chat_message.dart' as core;
import 'package:conduit_protocol/conduit_protocol.dart';

import 'message_blocks.dart';

/// Parsed wire blocks and artifacts for one assistant answer or version.
final class ParsedBlocks {
  const ParsedBlocks({
    required this.blocks,
    required this.artifacts,
    this.closedPrefix,
  });

  final List<MessageBlockDto> blocks;
  final List<ArtifactDto> artifacts;

  /// Populated on streaming parses whenever the incremental closed prefix
  /// advances, so a synchronous finish can reuse it without re-parsing.
  final StreamingContentPrefix? closedPrefix;
}

/// One item in a [BlockParser.parseBatch] request: either a current assistant
/// message or an earlier version on it.
sealed class BatchBlockItem {
  const BatchBlockItem({required this.carriedSources});

  final List<core.ChatSourceReference> carriedSources;
}

/// A current assistant message to parse in a batch.
final class MessageBlockItem extends BatchBlockItem {
  const MessageBlockItem({
    required this.message,
    required super.carriedSources,
  });

  final core.ChatMessage message;
}

/// An earlier answer version to parse in a batch.
final class VersionBlockItem extends BatchBlockItem {
  const VersionBlockItem({
    required this.version,
    required super.carriedSources,
  });

  final core.ChatMessageVersion version;
}

/// One streaming or final snapshot for a live turn or comparison companion.
final class StreamBlockRequest {
  const StreamBlockRequest({
    required this.streamId,
    required this.answer,
    required this.content,
    required this.carriedSources,
    this.streaming,
    this.release = false,
  });

  /// Stable key for this answer's [StreamingContentBlocks] prefix cache inside
  /// the parser worker.
  final int streamId;
  final core.ChatMessage answer;
  final String content;
  final bool? streaming;
  final List<core.ChatSourceReference> carriedSources;

  /// Drops [streamId]'s incremental prefix cache after parsing (the turn's
  /// final snapshot).
  final bool release;
}

/// Parses assistant answers into protocol blocks and artifacts.
///
/// The default implementation ([BlockParserWorker]) runs on a single lazy
/// persistent background isolate so heavy markdown/block parsing never stalls
/// the calling isolate (iOS's main thread or `conduitd`'s event loop).
abstract interface class BlockParser {
  bool get isClosed;

  Future<List<ParsedBlocks>> parseBatch(List<BatchBlockItem> items);

  Future<ParsedBlocks> parseStream(StreamBlockRequest request);

  void releaseStream(int streamId);

  /// Stops accepting work and tears down synchronously without awaiting exit.
  void close();

  /// Stops accepting work and waits for any background isolate to exit.
  Future<void> dispose();
}

/// Executes [BlockParser] requests inline on the calling isolate.
final class InlineBlockParser implements BlockParser {
  final Map<int, _StreamState> _streams = <int, _StreamState>{};
  bool _closed = false;

  @override
  bool get isClosed => _closed;

  @override
  Future<List<ParsedBlocks>> parseBatch(List<BatchBlockItem> items) async {
    if (_closed) throw StateError('BlockParser is closed');
    return <ParsedBlocks>[for (final item in items) _parseBatchItem(item)];
  }

  @override
  Future<ParsedBlocks> parseStream(StreamBlockRequest request) async {
    if (_closed) throw StateError('BlockParser is closed');
    return _parseStreamRequest(request, _streams);
  }

  @override
  void releaseStream(int streamId) {
    _streams.remove(streamId);
  }

  @override
  void close() {
    _closed = true;
    _streams.clear();
  }

  @override
  Future<void> dispose() async {
    close();
  }
}

/// Single lazy persistent background isolate for [MessageBlocks] and
/// [TurnsService].
///
/// Nothing is spawned until the first parse request arrives. Streaming turns
/// keep their [StreamingContentBlocks] prefix cache inside the worker isolate
/// keyed by [StreamBlockRequest.streamId] so prefixes are never copied across
/// isolates.
final class BlockParserWorker implements BlockParser {
  Isolate? _isolate;
  Isolate? _exitingIsolate;
  Completer<void>? _exited;
  SendPort? _workerPort;
  ReceivePort? _responsePort;
  Future<SendPort>? _starting;
  Completer<SendPort>? _readyCompleter;
  int _nextId = 1;
  bool _closed = false;

  final Map<int, Completer<Object?>> _pending = <int, Completer<Object?>>{};

  @override
  bool get isClosed => _closed;

  /// Whether the background isolate has been started and not yet torn down.
  bool get isRunning => _isolate != null && !_closed;

  /// Number of requests currently registered and awaiting a worker reply.
  int get pendingCount => _pending.length;

  /// Whether a spawned isolate has finished exiting.
  bool get hasExited => _exited?.isCompleted ?? false;

  @override
  Future<List<ParsedBlocks>> parseBatch(List<BatchBlockItem> items) async {
    if (_closed) throw StateError('BlockParserWorker is closed');
    if (items.isEmpty) return const <ParsedBlocks>[];
    final port = _workerPort ?? await _ensureStarted();
    if (_closed) throw StateError('BlockParserWorker is closed');
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    port.send(_BatchCommand(id, _stripBatchItems(items)));
    final result = await completer.future;
    return result! as List<ParsedBlocks>;
  }

  @override
  Future<ParsedBlocks> parseStream(StreamBlockRequest request) async {
    if (_closed) throw StateError('BlockParserWorker is closed');
    final port = _workerPort ?? await _ensureStarted();
    if (_closed) throw StateError('BlockParserWorker is closed');
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    port.send(_StreamCommand(id, _stripStreamRequest(request)));
    final result = await completer.future;
    return result! as ParsedBlocks;
  }

  @override
  void releaseStream(int streamId) {
    if (_closed) return;
    final port = _workerPort;
    if (port != null) {
      port.send(_ReleaseCommand(streamId));
      return;
    }
    final starting = _starting;
    if (starting != null) {
      unawaited(
        starting.then((readyPort) {
          if (!_closed) readyPort.send(_ReleaseCommand(streamId));
        }, onError: (_) {}),
      );
    }
  }

  Future<SendPort> _ensureStarted() {
    final port = _workerPort;
    if (port != null) return Future<SendPort>.value(port);
    return _starting ??= _start();
  }

  Future<SendPort> _start() async {
    final responsePort = ReceivePort();
    final ready = Completer<SendPort>();
    // close() may complete [ready] with an error while Isolate.spawn is still
    // awaiting below, before [ready.future] has a direct awaiter.
    unawaited(ready.future.then<void>((_) {}, onError: (_) {}));
    _responsePort = responsePort;
    _readyCompleter = ready;
    responsePort.listen(_onMessage);

    final Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        _blockParserIsolateMain,
        responsePort.sendPort,
        debugName: 'conduit-block-parser',
      );
    } on Object catch (error, stack) {
      responsePort.close();
      if (identical(_responsePort, responsePort)) _responsePort = null;
      if (identical(_readyCompleter, ready)) _readyCompleter = null;
      _starting = null;
      if (!ready.isCompleted) ready.completeError(error, stack);
      rethrow;
    }

    final exitPort = ReceivePort();
    final exited = Completer<void>();
    isolate.addOnExitListener(exitPort.sendPort);
    unawaited(
      exitPort.first.whenComplete(() {
        exitPort.close();
        if (identical(_exitingIsolate, isolate)) _exitingIsolate = null;
        if (!exited.isCompleted) exited.complete();
      }),
    );
    _exited = exited;
    _exitingIsolate = isolate;

    if (_closed) {
      responsePort.close();
      isolate.kill(priority: Isolate.immediate);
      await exited.future.timeout(const Duration(seconds: 2), onTimeout: () {});
      if (!ready.isCompleted) {
        ready.completeError(StateError('BlockParserWorker is closed'));
      }
      throw StateError('BlockParserWorker is closed');
    }

    _isolate = isolate;
    final workerPort = await ready.future;
    if (_closed) {
      throw StateError('BlockParserWorker is closed');
    }
    _workerPort = workerPort;
    _starting = null;
    return workerPort;
  }

  void _onMessage(Object? message) {
    if (message is SendPort) {
      final ready = _readyCompleter;
      _readyCompleter = null;
      if (ready != null && !ready.isCompleted) {
        ready.complete(message);
      }
      return;
    }
    if (message is _BatchResult) {
      _pending.remove(message.id)?.complete(message.results);
      return;
    }
    if (message is _StreamResult) {
      _pending.remove(message.id)?.complete(message.result);
      return;
    }
    if (message is _ErrorResult) {
      _pending
          .remove(message.id)
          ?.completeError(
            StateError(message.message),
            StackTrace.fromString(message.stackTrace),
          );
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    final hadInFlight = _pending.isNotEmpty;
    final pending = _pending.values.toList(growable: false);
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('BlockParserWorker is closed'));
      }
    }
    final ready = _readyCompleter;
    _readyCompleter = null;
    if (ready != null && !ready.isCompleted) {
      ready.completeError(StateError('BlockParserWorker is closed'));
    }
    _responsePort?.close();
    _responsePort = null;
    final workerPort = _workerPort;
    _workerPort = null;
    final isolate = _isolate;
    _isolate = null;
    if (isolate != null) {
      if (hadInFlight || workerPort == null) {
        isolate.kill(priority: Isolate.immediate);
      } else {
        workerPort.send(null);
      }
    }
  }

  @override
  Future<void> dispose() async {
    final starting = _starting;
    close();
    if (starting != null) {
      await starting.then<void>((_) {}, onError: (_) {});
    }
    final exited = _exited;
    if (exited == null || exited.isCompleted) return;
    await exited.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () async {
        _exitingIsolate?.kill(priority: Isolate.immediate);
        await exited.future.timeout(
          const Duration(seconds: 2),
          onTimeout: () {},
        );
      },
    );
  }
}

List<BatchBlockItem> _stripBatchItems(List<BatchBlockItem> items) =>
    <BatchBlockItem>[
      for (final item in items)
        if (item is MessageBlockItem && item.message.versions.isNotEmpty)
          MessageBlockItem(
            message: item.message.copyWith(
              versions: const <core.ChatMessageVersion>[],
            ),
            carriedSources: item.carriedSources,
          )
        else
          item,
    ];

StreamBlockRequest _stripStreamRequest(StreamBlockRequest request) {
  final answer = request.answer;
  if (answer.versions.isEmpty && answer.content.isEmpty) return request;
  return StreamBlockRequest(
    streamId: request.streamId,
    answer: answer.copyWith(
      content: '',
      versions: const <core.ChatMessageVersion>[],
    ),
    content: request.content,
    carriedSources: request.carriedSources,
    streaming: request.streaming,
    release: request.release,
  );
}

ParsedBlocks _parseBatchItem(BatchBlockItem item) => switch (item) {
  MessageBlockItem(:final message, :final carriedSources) => ParsedBlocks(
    blocks: MessageBlocks.toDtos(
      assistantMessageBlocks(message, carriedSources: carriedSources),
    ),
    artifacts: MessageBlocks.artifacts(message.content),
  ),
  VersionBlockItem(:final version, :final carriedSources) => ParsedBlocks(
    blocks: MessageBlocks.toDtos(
      assistantVersionBlocks(version, carriedSources: carriedSources),
    ),
    artifacts: MessageBlocks.artifacts(version.content),
  ),
};

final class _StreamState {
  final StreamingContentBlocks live = StreamingContentBlocks();
  String reportedPrefix = '';
  List<int> reportedSourceNumbers = const <int>[];
}

ParsedBlocks _parseStreamRequest(
  StreamBlockRequest request,
  Map<int, _StreamState> streams,
) {
  final state = request.release
      ? streams.remove(request.streamId)
      : streams.putIfAbsent(request.streamId, _StreamState.new);
  final live = state?.live;
  final blocks = MessageBlocks.toDtos(
    assistantMessageBlocks(
      request.answer,
      content: request.content,
      streaming: request.streaming,
      live: live,
      carriedSources: request.carriedSources,
    ),
  );
  final artifacts = MessageBlocks.artifacts(request.content);
  StreamingContentPrefix? closedPrefix;
  if (state != null && !request.release) {
    final closed = state.live.closedPrefix;
    if (closed == null) {
      state.reportedPrefix = '';
      state.reportedSourceNumbers = const <int>[];
    } else if (closed.prefix != state.reportedPrefix ||
        !const ListEquality<int>().equals(
          closed.sourceNumbers,
          state.reportedSourceNumbers,
        )) {
      state.reportedPrefix = closed.prefix;
      state.reportedSourceNumbers = closed.sourceNumbers;
      closedPrefix = closed;
    }
  }
  return ParsedBlocks(
    blocks: blocks,
    artifacts: artifacts,
    closedPrefix: closedPrefix,
  );
}

void _blockParserIsolateMain(SendPort mainPort) {
  final commandPort = ReceivePort();
  final streams = <int, _StreamState>{};
  mainPort.send(commandPort.sendPort);
  commandPort.listen((Object? command) {
    if (command == null) {
      streams.clear();
      commandPort.close();
      return;
    }
    if (command is _ReleaseCommand) {
      streams.remove(command.streamId);
      return;
    }
    if (command is _BatchCommand) {
      try {
        final results = <ParsedBlocks>[
          for (final item in command.items) _parseBatchItem(item),
        ];
        mainPort.send(_BatchResult(command.id, results));
      } on Object catch (error, stack) {
        mainPort.send(_ErrorResult(command.id, error.toString(), '$stack'));
      }
      return;
    }
    if (command is _StreamCommand) {
      try {
        final result = _parseStreamRequest(command.request, streams);
        mainPort.send(_StreamResult(command.id, result));
      } on Object catch (error, stack) {
        mainPort.send(_ErrorResult(command.id, error.toString(), '$stack'));
      }
    }
  });
}

final class _BatchCommand {
  const _BatchCommand(this.id, this.items);
  final int id;
  final List<BatchBlockItem> items;
}

final class _StreamCommand {
  const _StreamCommand(this.id, this.request);
  final int id;
  final StreamBlockRequest request;
}

final class _ReleaseCommand {
  const _ReleaseCommand(this.streamId);
  final int streamId;
}

final class _BatchResult {
  const _BatchResult(this.id, this.results);
  final int id;
  final List<ParsedBlocks> results;
}

final class _StreamResult {
  const _StreamResult(this.id, this.result);
  final int id;
  final ParsedBlocks result;
}

final class _ErrorResult {
  const _ErrorResult(this.id, this.message, this.stackTrace);
  final int id;
  final String message;
  final String stackTrace;
}
