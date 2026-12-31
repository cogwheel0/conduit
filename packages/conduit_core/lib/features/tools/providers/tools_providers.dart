import 'dart:async';

import 'package:riverpod/riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/held_for_account.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/tools_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/list_loads.dart';
import 'package:conduit_core/utils/list_repeats.dart';
import 'package:conduit_core/utils/read_settled.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

part 'tools_providers.g.dart';

@Riverpod(keepAlive: true, retry: repeatedByListRepeats)
class ToolsList extends _$ToolsList with HeldForAccount<List<Tool>> {
  @override
  Future<List<Tool>> build() async {
    startForAccount();
    // This build's own Ref: [ref] reads the provider's current one, so after
    // an await only this one tells whether Riverpod retired the build.
    final buildRef = ref;
    ref.onDispose(_repeats.cancel);
    final isAuthenticated = ref.watch(isAuthenticatedProvider2);
    if (!isAuthenticated) {
      return const <Tool>[];
    }

    ref.watch(openWebUiAuthSessionEpochProvider);
    ref.watch(openWebUiDatabaseAccessProvider);
    ref.watch(openWebUiCertifiedDatabaseServerProvider);
    ref.watch(activeServerProvider);
    final storage = ref.watch(optimizedStorageServiceProvider);
    final toolsService = ref.watch(toolsServiceProvider);
    final cacheOwnership = toolsService == null
        ? null
        : _captureOwnership(toolsService);
    if (toolsService != null && cacheOwnership == null) {
      return const <Tool>[];
    }
    // A retired build runs on, but reads, publishes and saves nothing more:
    // the build that replaced it does.
    bool current() =>
        buildRef.mounted &&
        (cacheOwnership == null ||
            openWebUiCacheOwnershipIsCurrent(ref, cacheOwnership));
    final start = _loads.sinceNow(current: current);
    final cached = _withoutDeleted(await storage.getLocalTools(), start);
    if (!current()) return const <Tool>[];
    // What the server listed meanwhile is newer than what the device kept.
    if (start.isAnswered) return state.value ?? cached;
    if (cached.isNotEmpty) {
      if (start.isNewest) _scheduleWarmRefresh(toolsService);
      return cached;
    }

    if (toolsService == null) {
      return const [];
    }

    final load = _loads.start(current: current);
    final result = await AsyncValue.guard(() => _read(toolsService, load));
    load.finish();
    if (result.hasError && !await start.answered()) {
      if (current()) _repeatAfter(result.error!, current);
      Error.throwWithStackTrace(result.error!, result.stackTrace!);
    }
    return start.isAnswered && current()
        ? state.value ?? const <Tool>[]
        : const <Tool>[];
  }

  /// Goes by results: a read that has one is not dropped for a later one that
  /// has none, whether that one is still under way or failed.
  final ListLoads _loads = ListLoads();
  final ListRepeats _repeats = ListRepeats();

  /// Reads the list again behind [error], until it is there or [current] no
  /// longer is. One from before can still be held beside the error.
  void _repeatAfter(Object error, bool Function() current) {
    final rule = ref.container.retry;
    _repeats.start(
      error,
      missing: () => current() && state.hasError,
      read: () async {
        try {
          await readFromServer();
          return null;
        } catch (error) {
          return error;
        }
      },
      retry: (tries, error) => refusedByServer(error)
          ? null
          : (rule ?? ProviderContainer.defaultRetry)(tries, error),
    );
  }

  /// Reads the list again. A read already under way is not joined: it may
  /// have asked before the server's list changed. The list that is there, or
  /// on its way, stays when it can't be read. Completes once a list that was
  /// read is on the device, for the next start without a connection. Answers
  /// whether one was read: the list then holds it, or a later one.
  Future<bool> refresh() async {
    try {
      if (await readFromServer() == null) return false;
      await _loads.written;
      return true;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'refresh-failed',
        scope: 'tools',
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  /// [refresh] for a caller that goes by what the server says to it: answers
  /// this read's own list, or its own failure, whatever other reads do. Null
  /// when the account changed meanwhile.
  Future<List<Tool>?> readFromServer() async {
    final load = _loads.start(current: _sameAccount());
    try {
      if (!ref.read(isAuthenticatedProvider2)) {
        state = const AsyncData<List<Tool>>(<Tool>[]);
        return null;
      }
      final toolsService = ref.read(toolsServiceProvider);
      return toolsService == null ? null : await _read(toolsService, load);
    } finally {
      load.finish();
    }
  }

  /// The server ended the user's sign-in to tool [id], and the list can't be
  /// read again: the entry here says so too, now and on the device.
  Future<void> markSignedOut(String id) async {
    final tools = state.value;
    if (tools == null) return;
    final load = _loads.start(current: _sameAccount());
    _publish([
      for (final tool in tools)
        tool.id == id
            ? tool.copyWith(signedIn: false, needsSignIn: true)
            : tool,
    ], load);
    load.finish();
    await _loads.written;
  }

  /// The tools deleted on the server, each with where the reads stood then.
  final _deleted = <String, ListLoad>{};

  /// Takes tool [id], which the server just deleted, out of the list and off
  /// the device, also when the list can't be read again. A read that began
  /// before may still list it, and gives it up too.
  Future<void> removeDeleted(String id) async {
    final deletion = _deleted[id] = _loads.sinceNow(current: _sameAccount());
    final tools = state.value;
    if (tools != null && tools.any((tool) => tool.id == id)) {
      state = AsyncData<List<Tool>>(_withoutDeleted(tools, deletion));
    }
    final storage = ref.read(optimizedStorageServiceProvider);
    _save(deletion, () async {
      final kept = await storage.getLocalTools();
      if (!kept.any((tool) => tool.id == id) || !deletion.isCurrent) return;
      await storage.saveLocalTools(_withoutDeleted(kept, deletion));
    });
    await _loads.written;
  }

  /// [tools], as [load] read them, without those deleted since it began.
  List<Tool> _withoutDeleted(List<Tool> tools, ListLoad load) {
    bool gone(Tool tool) {
      final deletion = _deleted[tool.id];
      return deletion != null &&
          deletion.isCurrent &&
          !load.isAfter(deletion);
    }

    return tools.any(gone)
        ? [
            for (final tool in tools)
              if (!gone(tool)) tool,
          ]
        : tools;
  }

  /// Whether the account signed in now still is, asked later.
  bool Function() _sameAccount() {
    final toolsService = ref.read(toolsServiceProvider);
    final ownership = toolsService == null
        ? null
        : _captureOwnership(toolsService);
    return () =>
        ownership != null && openWebUiCacheOwnershipIsCurrent(ref, ownership);
  }

  void _scheduleWarmRefresh(ToolsService? service) {
    if (service == null) {
      return;
    }
    Future.microtask(() async {
      if (!ref.mounted) return;
      await refresh();
    });
  }

  /// Reads the list, and shows and keeps it unless a later read has one.
  /// Null when the account changed meanwhile.
  Future<List<Tool>?> _read(ToolsService service, ListLoad load) async {
    if (!load.isCurrent) return null;
    final tools = await service.getTools();
    if (!load.isCurrent) return null;
    if (!load.isSuperseded) _publish(tools, load);
    return tools;
  }

  void _publish(List<Tool> read, ListLoad load) {
    final tools = _withoutDeleted(read, load);
    load.gotResult();
    state = AsyncData<List<Tool>>(tools);
    final storage = ref.read(optimizedStorageServiceProvider);
    _save(load, () => storage.saveLocalTools(tools));
  }

  void _save(ListLoad load, Future<void> Function() save) => unawaited(
    load.write(save, unlessSuperseded: true).onError((error, stackTrace) {
      DebugLogger.error(
        'save-failed',
        scope: 'tools',
        error: error,
        stackTrace: stackTrace,
      );
    }),
  );

  OpenWebUiCacheOwnershipSnapshot? _captureOwnership(ToolsService service) {
    return captureOpenWebUiCacheOwnership(
      ref,
      api: service.apiService,
      requireAuthenticated: false,
    );
  }
}

@Riverpod(keepAlive: true)
class SelectedToolIds extends _$SelectedToolIds {
  @override
  List<String> build() => [];

  void set(List<String> ids) => state = List<String>.from(ids);
}

/// Tracks the currently selected terminal server for chat completions.
///
/// This mirrors OpenWebUI's `selectedTerminalId` behavior. The value may be a
/// backend-managed terminal `id` or a direct terminal `url`.
@Riverpod(keepAlive: true)
class SelectedTerminalId extends _$SelectedTerminalId {
  @override
  String? build() => null;

  void set(String? id) => state = id;

  void clear() => state = null;
}

/// The toggle filters a chat with [model] starts with: those set to "Start
/// enabled in new chats" on the model that it still offers, as Open WebUI's
/// own chat picks them.
List<String> defaultFilterIdsForModel(Model? model) {
  final offered = {for (final filter in model?.filters ?? const []) filter.id};
  if (offered.isEmpty) return const <String>[];
  final metadata = model?.metadata;
  final info = metadata?['info'];
  final defaults = <String>{};
  for (final meta in [metadata?['meta'], if (info is Map) info['meta']]) {
    if (meta is! Map) continue;
    final ids = meta['defaultFilterIds'];
    if (ids is List) defaults.addAll(ids.map((id) => id.toString()));
  }
  return [
    for (final id in defaults)
      if (offered.contains(id)) id,
  ];
}

/// What the selected filters follow: the model, its defaults, and the
/// filters it offers, so a filter the user turned on comes back when the
/// model offers it again.
(String?, String, String) _defaultFiltersKey(Model? model) => (
  model?.id,
  defaultFilterIdsForModel(model).join('\n'),
  [for (final filter in model?.filters ?? const <ToggleFilter>[]) filter.id]
      .join('\n'),
);

/// Provider for selected filter IDs (toggle filters enabled by user).
///
/// These filters are dynamically created by OpenWebUI filters with
/// `toggle = True` set in their module. They appear as toggleable
/// buttons in the chat input UI.
///
/// A new conversation starts from the selected model's default filters. On
/// a switch of model, as on Open WebUI 0.12.5, the new model's defaults apply
/// while the filters the user turned on or off stay so: one turned on stays
/// on where the new model offers it, and one turned off stays off.
@Riverpod(keepAlive: true)
class SelectedFilterIds extends _$SelectedFilterIds {
  /// What the user turned on and off since the conversation began. The
  /// notifier outlives a model switch, which rebuilds it.
  final Set<String> _added = <String>{};
  final Set<String> _removed = <String>{};
  Object? _session;

  @override
  List<String> build() {
    // Another chat or account starts from the defaults again.
    final session = ref.watch(chatPicksSessionProvider);
    if (!identical(session, _session)) {
      _session = session;
      _added.clear();
      _removed.clear();
    }
    ref.watch(selectedModelProvider.select(_defaultFiltersKey));
    final model = ref.read(selectedModelProvider);
    final defaults = defaultFilterIdsForModel(model);
    final offered = <String>{
      for (final filter in model?.filters ?? const <ToggleFilter>[]) filter.id,
    };
    return [
      for (final id in defaults)
        if (!_removed.contains(id)) id,
      for (final id in _added)
        if (offered.contains(id) && !defaults.contains(id)) id,
    ];
  }

  void set(List<String> ids) {
    final before = state.toSet();
    final after = ids.toSet();
    for (final id in after.difference(before)) {
      _added.add(id);
      _removed.remove(id);
    }
    for (final id in before.difference(after)) {
      _removed.add(id);
      _added.remove(id);
    }
    state = List<String>.from(ids);
  }

  /// Goes back to the selected model's default filters, for a new
  /// conversation.
  void reset() {
    _added.clear();
    _removed.clear();
    state = defaultFilterIdsForModel(ref.read(selectedModelProvider));
  }

  void toggle(String id) {
    if (state.contains(id)) {
      set(state.where((i) => i != id).toList());
    } else {
      set([...state, id]);
    }
  }

  void clear() => set(const <String>[]);
}
