import 'dart:async';

import 'package:riverpod/riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/toggle_filter.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/tools_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/list_loads.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

part 'tools_providers.g.dart';

@Riverpod(keepAlive: true)
class ToolsList extends _$ToolsList {
  @override
  Future<List<Tool>> build() async {
    // This build's own Ref: [ref] reads the provider's current one, so after
    // an await only this one tells whether Riverpod retired the build.
    final buildRef = ref;
    bool current() => buildRef.mounted;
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
    final cacheRead = _loads.sinceNow(current: current);
    final cached = await storage.getLocalTools();
    // A retired build runs on, but reads, publishes and saves nothing more:
    // the build that replaced it does.
    if (!current()) return const <Tool>[];
    if (cacheOwnership != null &&
        !openWebUiCacheOwnershipIsCurrent(ref, cacheOwnership)) {
      return const <Tool>[];
    }
    if (cached.isNotEmpty) {
      // A read of the server that started while the cache was read is newer
      // than what the cache holds, once it has a result.
      if (cacheRead.isSuperseded) return state.value ?? cached;
      if (cacheRead.isNewest) _scheduleWarmRefresh(toolsService);
      return cached;
    }

    if (toolsService == null) {
      return const [];
    }

    final load = _loads.start(current: current);
    final result = await AsyncValue.guard(() => _read(toolsService, load));
    load.finish();
    // A later read may still list them.
    if (result.hasError) await _loads.settled();
    if (load.isSuperseded) return state.value ?? const <Tool>[];
    return result.requireValue ?? const <Tool>[];
  }

  /// Goes by results: a read that has one is not dropped for a later one that
  /// has none, whether that one is still under way or failed.
  final ListLoads _loads = ListLoads();

  /// Reads the list again. A read already under way is not joined: it may
  /// have asked before the server's list changed. The list that is there, or
  /// on its way, stays when it can't be read.
  Future<void> refresh() async {
    try {
      await readFromServer();
    } catch (error, stackTrace) {
      DebugLogger.error(
        'refresh-failed',
        scope: 'tools',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// [refresh] for a caller that goes by what the server says to it: answers
  /// this read's own list, or its own failure, whatever other reads do. Null
  /// when the account changed meanwhile.
  Future<List<Tool>?> readFromServer() async {
    final load = _loads.start();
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
  Future<List<Tool>?> _read(ToolsService service, ListLoad load) async {
    final ownership = _captureOwnership(service);
    if (ownership == null) return null;
    final tools = await service.getTools();
    if (!openWebUiCacheOwnershipIsCurrent(ref, ownership)) return null;
    if (load.isSuperseded) return tools;
    load.gotResult();
    state = AsyncData<List<Tool>>(tools);
    final storage = ref.read(optimizedStorageServiceProvider);
    unawaited(
      load
          .write(() async {
            if (!openWebUiCacheOwnershipIsCurrent(ref, ownership)) return;
            await storage.saveLocalTools(tools);
          }, unlessSuperseded: true)
          .onError((error, stackTrace) {
            DebugLogger.error(
              'save-failed',
              scope: 'tools',
              error: error,
              stackTrace: stackTrace,
            );
          }),
    );
    return tools;
  }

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
