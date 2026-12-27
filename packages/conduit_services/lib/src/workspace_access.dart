import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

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
