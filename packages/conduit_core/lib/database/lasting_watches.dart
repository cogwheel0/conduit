import 'dart:async';

import 'package:drift/drift.dart';

/// Where drift keeps the transaction that code runs in.
const _transaction = #DatabaseConnectionUser;

/// Watches that go on after a transaction they were begun in.
///
/// Drift ends those with it, without an error. A provider can come to be built in
/// one: a write that looks at the account from inside its transaction has Riverpod
/// rebuild there what a change of the account reaches. Its list would stand still
/// from then on.
mixin LastingWatches on DatabaseConnectionUser {
  // Drift does not export the type of [stmt].
  @override
  Stream<T> createStream<T extends Object>(dynamic stmt) =>
      lastingWatch(() => super.createStream<T>(stmt));

  @override
  Stream<Set<TableUpdate>> tableUpdates([
    TableUpdateQuery query = const TableUpdateQuery.any(),
  ]) => lastingWatch(() => super.tableUpdates(query));
}

/// [watch], made and listened to outside the transaction this runs in, if any.
Stream<T> lastingWatch<T>(Stream<T> Function() watch) =>
    Zone.current[_transaction] == null
    ? watch()
    : Stream.multi((out) {
        final watching = runZoned(
          () => watch().listen(out.add, onError: out.addError, onDone: out.close),
          zoneValues: {_transaction: null},
        );
        out
          ..onPause = watching.pause
          ..onResume = watching.resume
          ..onCancel = watching.cancel;
      }, isBroadcast: true);
