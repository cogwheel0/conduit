/// What holds and lets go of the move of a chat made here to its server's id.
library;

import 'dart:async';

import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/drift.dart' show QueryExecutor, QueryInterceptor;
import 'package:test/test.dart';

import 'fake_owui_auth_server.dart';

/// The sync cycles a sign-in or a turn asks for, on a timer of the wall
/// clock, wait at the chat list from now on: none reads or looks up a chat,
/// or moves one, while the test holds or follows those itself.
void holdSyncCycles(FakeOwuiAuthServer owui) {
  final lists = owui.chats.holdChatLists = Completer<void>();
  addTearDown(() {
    if (!lists.isCompleted) lists.complete();
  });
}

/// A drain asked for now, once it waits at the outbox gate, ahead of any the
/// test makes next: the one that stores a chat made here once the gate
/// opens, while one asked for meanwhile, the turn's own, returns at once. It
/// writes to the outbox before it comes to the gate.
Future<({Future<void> over})> drainAlreadyWaiting(CoreRuntime runtime) async {
  final waits = Completer<void>();
  final over = runZoned(
    runtime.container.read(syncEngineProvider.notifier).drainNow,
    zoneValues: {DrainGate.waits: waits},
  );
  await waits.future;
  return (over: over);
}

/// Holds the lookups of a chat's move (its `chat_remap:` row) while [held]
/// is set; [asked] completes as the first one arrives.
final class MoveLookups extends QueryInterceptor {
  Completer<void>? held;
  Completer<void> asked = Completer<void>();

  /// Runs once, as a chat's current message is written.
  void Function()? onChosen;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final updated = await executor.runUpdate(statement, args);
    if (statement.contains('"current_message_id" = ?')) {
      final ran = onChosen;
      onChosen = null;
      ran?.call();
    }
    return updated;
  }

  /// Completed, and cleared, once an outbox op is next marked done (its row
  /// deleted): for a chat made here, the last step of its creation.
  Completer<void>? opDone;

  @override
  Future<int> runDelete(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final deleted = await executor.runDelete(statement, args);
    final done = opDone;
    if (done != null && statement.contains('outbox_ops')) {
      opDone = null;
      done.complete();
    }
    return deleted;
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final gate = held;
    if (gate != null &&
        args.any((a) => a is String && a.startsWith('chat_remap:'))) {
      if (!asked.isCompleted) asked.complete();
      await gate.future;
    }
    return executor.runSelect(statement, args);
  }
}

/// What every outbox drain waits for in these tests
/// ([outboxDrainGateProvider]): closed until [open], then open for good.
final class DrainGate {
  final Completer<void> _opened = Completer<void>();

  /// The zone's key of a completer for as its drain comes here.
  static const waits = #drainWaits;

  Future<void> wait() {
    final came = Zone.current[waits] as Completer<void>?;
    if (came != null && !came.isCompleted) came.complete();
    return _opened.future;
  }

  void open() {
    if (!_opened.isCompleted) _opened.complete();
  }
}
