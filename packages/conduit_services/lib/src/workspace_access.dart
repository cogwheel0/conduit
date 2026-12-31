import 'package:conduit_core/features/sharing/providers/resource_access_controller.dart'
    show ResourceAccessFailure;
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/network/unanswered.dart'
    show openWebUiChangeMayBeMade;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

/// Refuses to go on once the [session] a request was made in is over.
void requireWorkspaceSession(ProviderContainer container, Object session) {
  if (identical(session, container.read(openWebUiAuthSessionEpochProvider))) {
    return;
  }
  throw const RpcError(
    code: ConduitErrorCodes.sessionExpired,
    debugMessage: 'the account changed',
  );
}

/// Saves who has access to a workspace item, tells that it is [written], and
/// gives the item's [detail] as the server kept it. Not known to be saved, it
/// says so by the reason a sharing sheet knows.
Future<WorkspaceDetail> saveWorkspaceAccess(
  ProviderContainer container,
  WorkspaceAccessEdit edit, {
  required Future<String> Function() modelName,
  required void Function() written,
  required Future<WorkspaceDetail> Function() detail,
}) async {
  final session = container.read(openWebUiAuthSessionEpochProvider);
  var (saved, readsName) = (false, false);
  try {
    await writeWorkspaceAccess(
      container,
      edit,
      modelName: () async {
        readsName = true;
        final name = await modelName();
        readsName = false;
        return name;
      },
    );
    saved = true;
    written();
    final kept = await detail();
    requireWorkspaceSession(container, session);
    return kept;
  } catch (error) {
    if (saved) requireWorkspaceSession(container, session);
    final sameSession = identical(
      session,
      container.read(openWebUiAuthSessionEpochProvider),
    );
    final open = switch (error) {
      // An ended session is told as that.
      _ when !sameSession => false,
      DioException(:final response) when saved => response?.statusCode != 401,
      // A read before the write leaves nothing open.
      DioException(:final requestOptions) =>
        requestOptions.method != 'GET' && openWebUiChangeMayBeMade(error),
      // A proxy's page in place of the answer.
      FormatException() => !readsName,
      _ => saved,
    };
    if (!open) rethrow;
    throw RpcError(
      code: ConduitErrorCodes.connectionFailed,
      args: <String, String>{'reason': ResourceAccessFailure.notConfirmed.name},
      debugMessage: 'the new access was not confirmed',
    );
  }
}

/// Writes who has access to a workspace item, through its section's notifier.
/// A model's write takes its name along, which [modelName] reads.
Future<void> writeWorkspaceAccess(
  ProviderContainer container,
  WorkspaceAccessEdit edit, {
  required Future<String> Function() modelName,
}) async {
  final grants = [
    for (final grant in edit.grants)
      WorkspaceAccessGrantInput(
        principalType: WorkspacePrincipalType.named(grant.principalType),
        principalId: grant.principalId,
        permission: grant.write
            ? WorkspaceGrantPermission.write
            : WorkspaceGrantPermission.read,
      ),
  ];
  switch (edit.kind) {
    case WorkspaceKind.models:
      final session = container.read(openWebUiAuthSessionEpochProvider);
      final name = await modelName();
      // Read under one account, it is not written under the next.
      if (!identical(
        session,
        container.read(openWebUiAuthSessionEpochProvider),
      )) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the account changed',
        );
      }
      await container
          .read(workspaceModelsProvider.notifier)
          .updateAccess(edit.id, name, grants);
    case WorkspaceKind.knowledge:
      await container
          .read(workspaceKnowledgeProvider.notifier)
          .updateAccess(edit.id, grants);
    case WorkspaceKind.prompts:
      await container
          .read(workspacePromptsProvider.notifier)
          .updateAccess(edit.id, grants);
    case WorkspaceKind.tools:
      await container
          .read(workspaceToolsProvider.notifier)
          .updateAccess(edit.id, grants);
    case WorkspaceKind.skills:
      await container
          .read(workspaceSkillsProvider.notifier)
          .updateAccess(edit.id, grants);
  }
}
