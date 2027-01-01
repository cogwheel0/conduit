import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import 'dart:async';

import 'package:riverpod/riverpod.dart';
import 'package:mcp_dart/mcp_dart.dart' as mcp;

import 'package:conduit_core/models/tool.dart';

import 'package:conduit_core/providers/app_providers.dart';

import 'package:conduit_core/services/secure_credential_storage.dart';

import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_content.dart';
import 'package:conduit_core/features/direct_connections/services/direct_mcp_client.dart';
import 'package:conduit_core/features/direct_connections/services/direct_mcp_oauth.dart';
import 'package:conduit_core/features/direct_connections/services/direct_mcp_server_store.dart';
import 'package:conduit_core/features/direct_connections/services/direct_run_registry.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show connectionFailureKind;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';

import 'package:conduit_core/providers/host_ports.dart';

const String kDirectMcpToolIdPrefix = 'local_mcp:';

final directMcpServerStoreProvider = Provider<DirectMcpServerStore>((ref) {
  return DirectMcpServerStore(
    SecureCredentialStorage(instance: ref.watch(secureStorageProvider)),
  );
});

final directMcpOAuthCoordinatorProvider = Provider<DirectMcpOAuthCoordinator>((
  ref,
) {
  ref.watch(deviceConnectionsHeldProvider);
  final store = ref.watch(directMcpServerStoreProvider);
  final coordinator = DirectMcpOAuthCoordinator(
    store: store,
    launchBrowser: ref.read(openExternalUrlProvider).open,
  );
  ref.onDispose(() => unawaited(coordinator.close()));
  return coordinator;
});

final class DirectMcpServersController
    extends AsyncNotifier<List<DirectMcpServer>> {
  Future<void> _mutationQueue = Future<void>.value();
  bool _appDataClearBlocked = false;

  @override
  Future<List<DirectMcpServer>> build() async {
    ref.listen<List<String>>(selectedToolIdsProvider, (_, selected) {
      final servers = state.asData?.value;
      // While held it lists none, which says nothing of those there are.
      if (servers == null || ref.read(deviceConnectionsHeldProvider)) return;
      Future.microtask(() {
        if (ref.mounted) _sanitizeSelections(servers, selected);
      });
    });
    if (ref.watch(deviceConnectionsHeldProvider)) return Future.value(const []);
    final registry = ref.read(directRunRegistryProvider);
    final store = ref.watch(directMcpServerStoreProvider)
      ..resumeMutationsAfterAppDataClearAbort();
    final servers = await store.load();
    _synchronize(servers, registry);
    return servers;
  }

  Future<void> reload() => _serialize(() async {
    _requireMutationAdmission();
    final store = ref.read(directMcpServerStoreProvider);
    final registry = ref.read(directRunRegistryProvider);
    if (ref.mounted) state = const AsyncLoading();
    try {
      final servers = await store.load();
      _publish(servers, registry);
    } catch (error, stack) {
      if (ref.mounted) state = AsyncError(error, stack);
      rethrow;
    }
  });

  Future<List<DirectMcpServer>> upsert(
    DirectMcpServer server, {
    DirectMcpServer? expectedPrevious,
    bool endpointCredentialsConfirmed = false,
    bool oauthFlowCompletedForExactMutation = false,
  }) => _serialize(() async {
    _requireMutationAdmission();
    final registry = ref.read(directRunRegistryProvider);
    final oauth = ref.read(directMcpOAuthCoordinatorProvider);
    final store = ref.read(directMcpServerStoreProvider);
    await oauth.cancel(server.id);
    final servers = await store.upsert(
      server,
      expectedPrevious: expectedPrevious,
      endpointCredentialsConfirmed: endpointCredentialsConfirmed,
      oauthFlowCompletedForExactMutation: oauthFlowCompletedForExactMutation,
    );
    _publish(servers, registry);
    return servers;
  });

  Future<List<DirectMcpServer>> remove(String id) => _serialize(() async {
    _requireMutationAdmission();
    final registry = ref.read(directRunRegistryProvider);
    final oauth = ref.read(directMcpOAuthCoordinatorProvider);
    final store = ref.read(directMcpServerStoreProvider);
    await oauth.cancel(id);
    final servers = await store.remove(id);
    _publish(servers, registry);
    return servers;
  });

  Future<void> clear() => _serialize(() async {
    _requireMutationAdmission();
    final registry = ref.read(directRunRegistryProvider);
    final oauth = ref.read(directMcpOAuthCoordinatorProvider);
    final store = ref.read(directMcpServerStoreProvider);
    await oauth.cancelAll();
    await store.clear();
    _publish(const [], registry);
  });

  Future<List<DirectMcpServer>> rememberApproval(
    DirectMcpServer expectedServer,
    DirectMcpRememberedApproval approval,
  ) => _serialize(() async {
    _requireMutationAdmission();
    final registry = ref.read(directRunRegistryProvider);
    final store = ref.read(directMcpServerStoreProvider);
    final servers = await store.rememberApproval(expectedServer, approval);
    _publish(servers, registry);
    return servers;
  });

  Future<List<DirectMcpServer>> revokeRememberedApproval(
    DirectMcpServer expectedServer,
    String digest,
  ) => _serialize(() async {
    _requireMutationAdmission();
    final registry = ref.read(directRunRegistryProvider);
    final store = ref.read(directMcpServerStoreProvider);
    final servers = await store.revokeRememberedApproval(
      expectedServer,
      digest,
    );
    _publish(servers, registry);
    return servers;
  });

  Future<List<DirectMcpServer>> revokeAllRememberedApprovals(
    DirectMcpServer expectedServer,
  ) => _serialize(() async {
    _requireMutationAdmission();
    final registry = ref.read(directRunRegistryProvider);
    final store = ref.read(directMcpServerStoreProvider);
    final servers = await store.revokeAllRememberedApprovals(expectedServer);
    _publish(servers, registry);
    return servers;
  });

  Future<List<DirectMcpServer>> pruneRememberedApprovals(
    List<DirectMcpServer> expectedServers,
    Map<String, Set<String>> validFingerprints,
  ) => _serialize(() async {
    _requireMutationAdmission();
    final servers = await ref
        .read(directMcpServerStoreProvider)
        .pruneRememberedApprovals(expectedServers, validFingerprints);
    final previous = state.asData?.value;
    var changed = previous == null || previous.length != servers.length;
    for (var index = 0; !changed && index < servers.length; index++) {
      changed = !sameDirectMcpServerValues(previous![index], servers[index]);
    }
    if (changed) {
      _publish(servers, ref.read(directRunRegistryProvider));
    }
    return servers;
  });

  void _publish(List<DirectMcpServer> servers, DirectRunRegistry registry) {
    if (ref.mounted) state = AsyncData(servers);
    _synchronize(servers, registry);
  }

  void _synchronize(List<DirectMcpServer> servers, DirectRunRegistry registry) {
    registry.synchronizeMcpServers(servers);
    _sanitizeSelections(servers, ref.read(selectedToolIdsProvider));
  }

  Future<void> blockMutationsForAppDataClear() async {
    _appDataClearBlocked = true;
    await _mutationQueue;
    await Future.wait<void>([
      ref.read(directMcpServerStoreProvider).blockMutationsForAppDataClear(),
      ref.read(directMcpOAuthCoordinatorProvider).cancelAll(),
    ]);
  }

  void resumeMutationsAfterAppDataClearAbort() {
    _appDataClearBlocked = false;
    ref
        .read(directMcpServerStoreProvider)
        .resumeMutationsAfterAppDataClearAbort();
  }

  /// Lifts the barrier once the wipe has committed; Riverpod keeps this
  /// notifier across `invalidate`.
  void finishAppDataClear() => _appDataClearBlocked = false;

  void revokeRuntimeAfterIncompleteAppDataClear() {
    if (!ref.mounted) return;
    _appDataClearBlocked = false;
    _publish(const [], ref.read(directRunRegistryProvider));
  }

  void _sanitizeSelections(
    List<DirectMcpServer> servers,
    List<String> selected,
  ) {
    final valid = {
      for (final server in servers)
        if (server.enabled) '$kDirectMcpToolIdPrefix${server.id}',
    };
    final sanitized = selected
        .where(
          (id) => !id.startsWith(kDirectMcpToolIdPrefix) || valid.contains(id),
        )
        .toList(growable: false);
    if (!const ListEquality<Object?>().equals(selected, sanitized)) {
      ref.read(selectedToolIdsProvider.notifier).set(sanitized);
    }
  }

  Future<T> _serialize<T>(Future<T> Function() operation) {
    final result = _mutationQueue.then<T>(
      (_) => operation(),
      onError: (Object _, StackTrace _) => operation(),
    );
    _mutationQueue = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  void _requireMutationAdmission() {
    if (_appDataClearBlocked || ref.read(deviceConnectionsHeldProvider)) {
      throw StateError('MCP server changes are unavailable while signing out.');
    }
  }
}

final directMcpServersProvider =
    AsyncNotifierProvider<DirectMcpServersController, List<DirectMcpServer>>(
      DirectMcpServersController.new,
    );

typedef DirectMcpSessionBuilder = Future<DirectMcpToolSession> Function(
  List<DirectMcpServer> servers,
);

final directMcpSessionBuilderProvider = Provider<DirectMcpSessionBuilder>((
  ref,
) {
  final oauth = ref.watch(directMcpOAuthCoordinatorProvider);
  return (servers) async {
    final session = await DirectMcpToolSession.open(
      servers,
      authorizationResolver: oauth.accessTokenFor,
    );
    try {
      await ref
          .read(directMcpServersProvider.notifier)
          .pruneRememberedApprovals(servers, {
            for (final server in servers)
              server.id: {
                for (final definition in session.definitions)
                  if (definition.serverId == server.id)
                    definition.approvalFingerprint,
              },
          });
      return session;
    } catch (error, stackTrace) {
      return runDirectMcpContentOperation(
        operation: () => Error.throwWithStackTrace(error, stackTrace),
        close: session.close,
      );
    }
  };
});

typedef DirectMcpContentSessionBuilder =
    Future<DirectMcpContentSession> Function(DirectMcpServer server);

Future<T> _withDirectMcpContentSession<T>(
  DirectMcpContentSessionBuilder buildSession,
  DirectMcpServer server,
  Future<T> Function(DirectMcpContentSession session) operation,
) async {
  final session = await buildSession(server);
  return runDirectMcpContentOperation(
    operation: () => operation(session),
    close: session.close,
  );
}

@visibleForTesting
Future<T> runDirectMcpContentOperation<T>({
  required Future<T> Function() operation,
  required Future<void> Function() close,
}) async {
  Object? operationError;
  try {
    return await operation();
  } catch (error) {
    operationError = error;
    rethrow;
  } finally {
    try {
      await close();
    } catch (_) {
      if (operationError == null) rethrow;
    }
  }
}

final directMcpContentSessionBuilderProvider =
    Provider<DirectMcpContentSessionBuilder>((ref) {
      final oauth = ref.watch(directMcpOAuthCoordinatorProvider);
      return (server) => DirectMcpContentSession.open(
        server,
        authorizationResolver: oauth.accessTokenFor,
      );
    });

typedef DirectMcpContentInventoryLoader =
    Future<DirectMcpContentInventory> Function(DirectMcpServer server);

final directMcpContentInventoryLoaderProvider =
    Provider<DirectMcpContentInventoryLoader>((ref) {
      final buildSession = ref.watch(directMcpContentSessionBuilderProvider);
      return (server) => _withDirectMcpContentSession(
        buildSession,
        server,
        (session) => session.loadInventory(),
      );
    });

typedef DirectMcpPromptPreviewLoader = Future<DirectMcpPromptPreview> Function(
  DirectMcpServer server,
  DirectMcpPromptSummary prompt,
  Map<String, String> arguments,
  mcp.AbortSignal signal,
);

final directMcpPromptPreviewLoaderProvider =
    Provider<DirectMcpPromptPreviewLoader>((ref) {
      final buildSession = ref.watch(directMcpContentSessionBuilderProvider);
      return (server, prompt, arguments, signal) =>
          _withDirectMcpContentSession(
            buildSession,
            server,
            (session) => session.getPrompt(prompt, arguments, signal: signal),
          );
    });

typedef DirectMcpResourcePreviewLoader =
    Future<DirectMcpResourcePreview> Function(
      DirectMcpServer server,
      DirectMcpResourceSummary resource,
      mcp.AbortSignal signal,
    );

final directMcpResourcePreviewLoaderProvider =
    Provider<DirectMcpResourcePreviewLoader>((ref) {
      final buildSession = ref.watch(directMcpContentSessionBuilderProvider);
      return (server, resource, signal) => _withDirectMcpContentSession(
        buildSession,
        server,
        (session) => session.readResource(resource, signal: signal),
      );
    });

/// Volatile prompt/resource summaries for one enabled server.
final directMcpContentInventoryProvider = FutureProvider.autoDispose
    .family<DirectMcpContentInventory, String>((ref, serverId) async {
      final servers = await ref.watch(directMcpServersProvider.future);
      final matches = servers.where(
        (server) => server.id == serverId && server.enabled,
      );
      if (matches.length != 1) {
        throw const DirectProviderException(
          'The MCP content server is unavailable.',
        );
      }
      return ref.watch(directMcpContentInventoryLoaderProvider)(matches.single);
    });

/// What one enabled server offers, as it says itself. Each is asked on its own, so
/// none waits for another, or goes with it.
final _directMcpServerSpecsProvider =
    FutureProvider.family<List<Map<String, dynamic>>, String>((ref, id) async {
      final servers = await ref.watch(directMcpServersProvider.future);
      final server = servers
          .where((server) => server.id == id && server.enabled)
          .firstOrNull;
      if (server == null) return const [];
      final session = await ref.watch(directMcpSessionBuilderProvider)([server]);
      try {
        return [
          for (final definition in session.definitions)
            Map<String, dynamic>.from(
              definition.toFunctionJson()['function']! as Map,
            ),
        ];
      } finally {
        await session.close();
      }
    });

const _unreachable = 'unreachable';
const _unlisted = 'unlisted';

/// Whether [tool] is a server of this device that could not be reached when it was
/// last asked ([directMcpToolsProvider]).
bool directMcpToolIsAway(Tool tool) =>
    tool.id.startsWith(kDirectMcpToolIdPrefix) &&
    tool.meta?[_unreachable] == true;

/// Whether [tool] is a server of this device that was reached, but of which no tools
/// can be used: it refused to list them, or they are more than is taken here.
bool directMcpToolIsUnlisted(Tool tool) =>
    tool.id.startsWith(kDirectMcpToolIdPrefix) && tool.meta?[_unlisted] == true;

/// The servers switched on in Settings, for the Direct composer: each from the
/// start, whether it has answered or not. Never persisted to Drift.
final directMcpToolsProvider = FutureProvider<List<Tool>>((ref) async {
  final servers = await ref.watch(directMcpServersProvider.future);
  return List.unmodifiable([
    for (final server in servers)
      if (server.enabled)
        if (ref.watch(_directMcpServerSpecsProvider(server.id)) case final asked)
          Tool(
            id: '$kDirectMcpToolIdPrefix${server.id}',
            name: server.name,
            description: 'MCP tools available from this server.',
            specs: asked.value ?? const [],
            meta: {
              'source': 'local_mcp',
              if (asked.hasError)
                connectionFailureKind(asked.error) == null
                        ? _unlisted
                        : _unreachable:
                    true,
            },
          ),
  ]);
});

/// Asks the servers that gave no list again, but for one that is being asked: they can
/// be back by now.
void askDirectMcpServersAgain(ProviderContainer container) {
  // Reading the list is what asks them first, which only a Direct chat does.
  if (!container.read(directMcpToolsProvider.exists)) return;
  for (final tool in container.read(directMcpToolsProvider).value ?? const <Tool>[]) {
    if (!directMcpToolIsAway(tool) && !directMcpToolIsUnlisted(tool)) continue;
    final server = _directMcpServerSpecsProvider(
      tool.id.substring(kDirectMcpToolIdPrefix.length),
    );
    if (!container.read(server).isLoading) container.invalidate(server);
  }
}
