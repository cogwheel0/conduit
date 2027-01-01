import 'dart:async';
import 'dart:math' as math;

import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_session.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/unanswered_deletes.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:riverpod/riverpod.dart';

/// Deletes the items of a list: gone from it at once, and back in their place where
/// that is refused.
mixin WorkspaceDeleting<T>
    on
        AnyNotifier<
          AsyncValue<WorkspaceCollectionState<T>>,
          WorkspaceCollectionState<T>
        > {
  /// The items being deleted, for the session [_deletesOf].
  late UnansweredDeletes<String, T> _held;
  Object? _deletesOf;

  UnansweredDeletes<String, T> get _deletes {
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    if (!identical(session, _deletesOf)) {
      _deletesOf = session;
      _held = UnansweredDeletes(idOf);
    }
    return _held;
  }

  String idOf(T item);

  Future<void> refresh();

  /// What was read before a delete, or is written back after a failure, has the item
  /// still.
  @override
  set state(AsyncValue<WorkspaceCollectionState<T>> value) =>
      super.state = switch (value) {
        AsyncData(:final value) => AsyncData(left(value)),
        _ => value,
      };

  /// [list] without what is being deleted.
  WorkspaceCollectionState<T> left(WorkspaceCollectionState<T> list) {
    final items = _deletes.left(list.items);
    final gone = list.items.length - items.length;
    return gone == 0
        ? list
        : list.copyWith(items: items, total: math.max(0, list.total - gone));
  }

  /// Deletes item [id] with [send], and then does [after].
  Future<void> deleting(
    String id, {
    required String name,
    required Future<bool> Function(ApiService api) send,
    required Future<void> Function(WorkspaceSessionIdentity session) after,
  }) {
    final session = WorkspaceSessionIdentity.read(ref);
    final deletes = _deletes;
    (String, String, String)? listed() => switch (state.asData?.value) {
      final list? => (list.query, list.view, list.source),
      null => null,
    };
    final from = listed();
    return deletes.press(
      id,
      shows: () {
        final list = session.isCurrent(ref) ? state.asData?.value : null;
        if (list == null) return;
        if (deletes.isOut(id)) {
          state = AsyncData(list);
        } else if (listed() != from) {
          // Another search or filter by now, which may not have the item.
          refresh().ignore();
        } else {
          final items = deletes.back(id, list.items);
          state = AsyncData(
            list.copyWith(
              items: items,
              total: list.total + items.length - list.items.length,
            ),
          );
        }
      },
      send: () async {
        // The server's answer first: [WorkspaceSessionChanged] then means it is
        // deleted, for an account since gone.
        if (!await send(session.api)) {
          throw StateError('The delete was not confirmed.');
        }
        session.ensureCurrent(ref);
        await after(session);
        await refreshWorkspaceAfterWrite(session, ref, name, refresh, () {});
      },
    );
  }
}
