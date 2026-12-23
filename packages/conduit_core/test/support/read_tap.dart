import 'package:drift/drift.dart';

/// Runs [onRead] once, as the next read of [table] (the outbox unless
/// named) returns.
class ReadTap extends QueryInterceptor {
  ReadTap([this.table = 'outbox_ops']);

  final String table;
  void Function()? onRead;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    final read = onRead;
    if (read != null && statement.contains('FROM "$table"')) {
      onRead = null;
      read();
    }
    return rows;
  }
}
