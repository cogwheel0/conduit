import 'dart:async';

import 'package:drift/drift.dart';

/// Lands [land] the first time a question's answers are read, from outside
/// whatever transaction that read is in, before the read returns: as the
/// drainer finishes an op meanwhile.
class AnswersReadHook extends QueryInterceptor {
  Future<void> Function()? land;
  bool landed = false;
  Completer<void>? _sent;

  /// Runs once, as the answers have been read.
  void Function()? onRead;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    final answersRead =
        statement.contains('FROM "messages"') &&
        statement.contains('"parent_id" = ?');
    final read = onRead;
    if (read != null && answersRead) {
      onRead = null;
      read();
    }
    final landing = land;
    if (landing != null && answersRead) {
      land = null;
      final sent = _sent = Completer<void>();
      unawaited(Zone.root.run(landing).then((_) => landed = true));
      await sent.future;
    }
    return rows;
  }

  @override
  Future<int> runDelete(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    final sent = _sent;
    _sent = null;
    final deleting = executor.runDelete(statement, args);
    sent?.complete();
    return deleting;
  }
}
