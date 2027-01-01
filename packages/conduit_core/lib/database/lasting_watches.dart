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

/// What [run] begins (a listener, a timer) reads the database outside the
/// transaction this runs in, if any, which it can outlive.
T outsideTransaction<T>(T Function() run) => Zone.current[_transaction] == null
    ? run()
    : runZoned(run, zoneValues: {_transaction: null});

/// [watch], made and listened to outside the transaction this runs in, if any.
Stream<T> lastingWatch<T>(Stream<T> Function() watch) =>
    Zone.current[_transaction] == null
    ? watch()
    : Stream.multi((out) {
        final watching = outsideTransaction(
          () => watch().listen(out.add, onError: out.addError, onDone: out.close),
        );
        out
          ..onPause = watching.pause
          ..onResume = watching.resume
          ..onCancel = watching.cancel;
      }, isBroadcast: true);

/// [read]'s result now and after each of [changes], made after the change, as
/// drift's `watch()` does. A result a later change made stale is dropped.
Stream<T> readAfterEach<T>(
  Stream<Object?> Function() changes,
  Future<T> Function() read,
) => lastingWatch(() {
  late final StreamController<T> controller;
  StreamSubscription<Object?>? changing;
  var reading = false;
  var changed = false;
  Future<void> readLatest() async {
    if (reading) {
      changed = true;
      return;
    }
    reading = true;
    try {
      do {
        changed = false;
        try {
          final result = await read();
          if (!changed && !controller.isClosed) controller.add(result);
        } catch (error, stackTrace) {
          if (!changed && !controller.isClosed) {
            controller.addError(error, stackTrace);
          }
        }
      } while (changed && !controller.isClosed);
    } finally {
      reading = false;
    }
  }

  controller = StreamController<T>(
    onListen: () {
      changing = changes().listen(
        (_) => readLatest(),
        onDone: controller.close,
      );
      readLatest();
    },
    onCancel: () => changing?.cancel(),
  );
  return controller.stream;
});
