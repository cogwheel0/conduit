import 'dart:async';

import 'package:conduit_services/conduit_services.dart';

/// Parses as the daemon does, but holds one batch until the test lets it go.
final class HeldBlockParser implements BlockParser {
  final InlineBlockParser _inner = InlineBlockParser();
  ({Completer<void> reached, Completer<void> released})? _next;

  /// Holds the next batch: [reached] completes when it starts, and it ends
  /// once [release] is called.
  ({Future<void> reached, void Function() release}) holdNext() {
    final held = (reached: Completer<void>(), released: Completer<void>());
    _next = held;
    return (reached: held.reached.future, release: held.released.complete);
  }

  @override
  bool get isClosed => _inner.isClosed;

  @override
  Future<List<ParsedBlocks>> parseBatch(List<BatchBlockItem> items) async {
    final held = _next;
    _next = null;
    if (held != null) {
      held.reached.complete();
      await held.released.future;
    }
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
