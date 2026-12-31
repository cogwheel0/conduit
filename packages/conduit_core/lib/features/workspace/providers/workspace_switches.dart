import 'dart:async';

import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/features/workspace/providers/workspace_session.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/unanswered_switches.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:riverpod/riverpod.dart';

/// The items of the account in use whose switch is not answered yet.
final workspaceSwitchesProvider = Provider<WorkspaceSwitches>((ref) {
  ref.watch(openWebUiAuthSessionEpochProvider);
  return WorkspaceSwitches();
});

final class WorkspaceSwitches {
  final models = WorkspaceSwitch<WorkspaceModelSummary>(
    flip: (api, id) => api.toggleWorkspaceModel(id),
    read: (api, id) => api.getWorkspaceModel(id),
    isOn: (model) => model.isActive,
    idOf: (model) => model.id,
    turned: (model, on) => model.turned(on),
    forgets: (ref, id) => ref.invalidate(workspaceModelDetailProvider(id)),
  );
  final prompts = WorkspaceSwitch<WorkspacePromptSummary>(
    flip: (api, id) => api.toggleWorkspacePrompt(id),
    read: (api, id) => api.getWorkspacePrompt(id),
    isOn: (prompt) => prompt.isActive,
    idOf: (prompt) => prompt.id,
    turned: (prompt, on) => prompt.turned(on),
    forgets: (ref, id) => ref.invalidate(workspacePromptDetailProvider(id)),
  );
  final tools = WorkspaceSwitch<WorkspaceToolSummary>(
    flip: (api, id) => api.toggleWorkspaceTool(id),
    read: (api, id) async =>
        WorkspaceToolSummary.fromJson(await api.getTool(id)),
    isOn: (tool) => tool.isActive ?? true,
    idOf: (tool) => tool.id,
    turned: (tool, on) => tool.turned(on),
    forgets: (ref, id) => ref.invalidate(workspaceToolDetailProvider(id)),
  );
  final skills = WorkspaceSwitch<WorkspaceSkillSummary>(
    flip: (api, id) => api.toggleWorkspaceSkill(id),
    read: (api, id) => api.getWorkspaceSkill(id),
    isOn: (skill) => skill.isActive,
    idOf: (skill) => skill.id,
    turned: (skill, on) => skill.turned(on),
    forgets: (ref, id) => ref.invalidate(workspaceSkillDetailProvider(id)),
  );
}

/// The switches of one kind of item. Open WebUI's request turns an item round and names
/// no side, so its answer says where the item is, and an item whose answer did not come
/// is read before it is turned again.
final class WorkspaceSwitch<T> {
  WorkspaceSwitch({
    required this._flip,
    required this._read,
    required this.isOn,
    required this._idOf,
    required this._turned,
    required this._forgets,
  });

  final Future<T?> Function(ApiService api, String id) _flip;
  final Future<T?> Function(ApiService api, String id) _read;
  final bool Function(T item) isOn;
  final String Function(T item) _idOf;
  final T Function(T item, bool on) _turned;
  final void Function(Ref ref, String id) _forgets;

  final _switches = UnansweredSwitches<String>();
  final _unsure = <String>{};

  /// The server's last word on an item since its switch was at rest.
  final _confirmed = <String, T>{};

  /// Why the last request about an item failed, where it was read after that.
  final _failed = <String, (Object, StackTrace)>{};

  /// The side to show for [id], which a list has on [said].
  bool shown(String id, bool said) => _switches.shown(id, said);

  /// Item [id] as the server had it last, of the presses asked for last. What was
  /// refused after that leaves it so. Null where none of them went through.
  T? confirmed(String id) => _confirmed[id];

  Future<bool> _turn(
    Ref ref,
    WorkspaceSessionIdentity session,
    String id,
    bool on,
  ) async {
    bool side(T? item) {
      if (item == null) {
        throw StateError('The switch was answered with no record.');
      }
      _unsure.remove(id);
      _confirmed[id] = item;
      return isOn(item);
    }

    session.ensureCurrent(ref);
    _failed.remove(id);
    if (_unsure.contains(id)) {
      if (side(await _read(session.api, id)) == on) return on;
      session.ensureCurrent(ref);
    }
    _unsure.add(id);
    try {
      return side(await _flip(session.api, id));
    } on DioException catch (error, stackTrace) {
      final status = error.response?.statusCode ?? 0;
      if (status >= 400 && status < 500) {
        _unsure.remove(id);
        rethrow;
      }
      if (!session.isCurrent(ref)) rethrow;
      final read = side(await _read(session.api, id));
      if (read != on) _failed[id] = (error, stackTrace);
      return read;
    }
  }
}

mixin WorkspaceSwitching<T>
    on
        AnyNotifier<
          AsyncValue<WorkspaceCollectionState<T>>,
          WorkspaceCollectionState<T>
        > {
  WorkspaceSwitch<T> get itsSwitch;

  Future<void> refresh();

  /// Turns item [id] on or off. Shown at once ([WorkspaceSwitch.shown]), and as the
  /// server has it where that is refused, which throws. `last` is as
  /// [UnansweredSwitches.press] answers; `item` is as the server answered.
  Future<({bool last, T? item})> setActive(String id, bool on) async {
    final session = WorkspaceSessionIdentity.read(ref);
    final its = itsSwitch;
    if (!its._switches.isOut(id)) its._confirmed.remove(id);
    final bool last;
    try {
      last = await its._switches.press(
        id,
        on,
        said: !on,
        send: (on) => its._turn(ref, session, id, on),
        shows: (_) => _update(session, (items) => items),
      );
    } catch (_) {
      if (session.isCurrent(ref) && _takeConfirmed(session, id) != null) {
        await _refreshed(session);
      }
      rethrow;
    }
    session.ensureCurrent(ref);
    final item = last ? _takeConfirmed(session, id) : its.confirmed(id);
    if (last && item != null) {
      await _refreshed(session);
      // Read after it failed, and still on the other side.
      if (its._failed[id] case (
        final error,
        final stackTrace,
      )? when its.isOn(item) != on) {
        Error.throwWithStackTrace(error, stackTrace);
      }
    }
    return (last: last, item: item);
  }

  /// The chat follows the list as it is read: what it offers and has chosen.
  Future<void> _refreshed(WorkspaceSessionIdentity session) =>
      refreshWorkspaceAfterWrite(session, ref, 'switch', refresh, () {});

  /// Lists item [id] as the server confirmed it, if it did, and answers it so.
  T? _takeConfirmed(WorkspaceSessionIdentity session, String id) {
    final its = itsSwitch;
    final confirmed = its.confirmed(id);
    if (confirmed == null) return null;
    // The answer leaves out what the account may do with it.
    final listed = (state.asData?.value.items ?? <T>[])
        .where((it) => its._idOf(it) == id)
        .firstOrNull;
    final item = listed == null
        ? confirmed
        : its._turned(listed, its.isOn(confirmed));
    _update(
      session,
      (items) => [for (final it in items) its._idOf(it) == id ? item : it],
    );
    its._forgets(ref, id);
    return item;
  }

  void _update(
    WorkspaceSessionIdentity session,
    List<T> Function(List<T> items) change,
  ) {
    final current = session.isCurrent(ref) ? state.asData?.value : null;
    if (current == null) return;
    state = AsyncData(current.copyWith(items: change(current.items)));
  }
}
