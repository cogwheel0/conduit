import 'dart:async';
import 'dart:math' as math;

import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_session.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/unanswered_deletes.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:riverpod/riverpod.dart';

/// The items of one list that the account in use is deleting.
final _deletesProvider = Provider.family<UnansweredDeletes<String>, Type>((
  ref,
  _,
) {
  ref.watch(openWebUiAuthSessionEpochProvider);
  return UnansweredDeletes();
});

/// Deletes the items of a list: gone from it at once, and back in their place where
/// that is refused.
mixin WorkspaceDeleting<T>
    on
        AnyNotifier<
          AsyncValue<WorkspaceCollectionState<T>>,
          WorkspaceCollectionState<T>
        > {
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
    final deletes = ref.read(_deletesProvider(T));
    final items = [
      for (final item in list.items)
        if (!deletes.isOut(idOf(item))) item,
    ];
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
    final deletes = ref.read(_deletesProvider(T));
    final before = state.asData?.value.items ?? <T>[];
    final at = before.indexWhere((item) => idOf(item) == id);
    return deletes.press(
      id,
      shows: () {
        final list = session.isCurrent(ref) ? state.asData?.value : null;
        if (list == null) return;
        if (deletes.isOut(id)) {
          state = AsyncData(list);
        } else if (at >= 0 && !list.items.any((item) => idOf(item) == id)) {
          state = AsyncData(
            list.copyWith(
              items: [...list.items]
                ..insert(math.min(at, list.items.length), before[at]),
              total: list.total + 1,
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
