import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/features/workspace/models/workspace_knowledge.dart';
import 'package:conduit_core/features/workspace/models/workspace_model_draft.dart';
import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit_core/features/workspace/models/workspace_tool_content.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/features/workspace/services/workspace_model_avatar_source.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

/// Milliseconds from Open WebUI's stamps, which are seconds in most
/// places and nanoseconds in a few.
int? workspaceTime(int stamp) => switch (stamp) {
  <= 0 => null,
  final v when v > 100000000000000000 => v ~/ 1000000,
  final v when v > 100000000000000 => v ~/ 1000,
  final v when v > 100000000000 => v,
  final v => v * 1000,
};

/// The editors' form of what the server says of an item: read, or answered
/// to a change.
final class WorkspaceDetails {
  const WorkspaceDetails(this._container);

  final ProviderContainer _container;

  WorkspaceDetail model(WorkspaceModelSummary model) {
    final draft = WorkspaceModelDraft.fromSummary(model);
    return WorkspaceDetail(
      kind: WorkspaceKind.models,
      model: WorkspaceModelDto(
        id: draft.id,
        name: draft.name,
        baseModelId: draft.baseModelId,
        description: draft.description,
        imageUrl: draft.profileImageUrl,
        imageSource: switch (workspaceModelAvatarSource(
          draft.profileImageUrl,
          serverBaseUrl: _container.read(apiServiceProvider)?.serverConfig.url,
        )) {
          WorkspaceModelAvatarSource.inline => WorkspaceImageSource.inline,
          WorkspaceModelAvatarSource.server => WorkspaceImageSource.server,
          WorkspaceModelAvatarSource.remote => WorkspaceImageSource.remote,
        },
        tags: draft.tags,
        system: draft.system,
        stop: draft.stop,
        suggestionPrompts: draft.suggestionPrompts,
        capabilities: draft.capabilities,
        knowledge: <WorkspaceRelation>[
          for (final k in draft.knowledge)
            WorkspaceRelation(id: k.id, name: k.name),
        ],
        toolIds: draft.toolIds,
        skillIds: draft.skillIds,
        filterIds: draft.filterIds,
        defaultFilterIds: draft.defaultFilterIds,
        actionIds: draft.actionIds,
        defaultFeatureIds: draft.defaultFeatureIds,
        ttsVoice: draft.ttsVoice,
        terminalId: draft.terminalId,
        builtinTools: draft.builtinTools,
        active: draft.isActive,
        hidden: draft.hidden,
        params: draft.advancedParams,
      ),
      grants: _grants(model.accessGrants),
      writeAccess: writable(model.writeAccess, model.userId),
      ownerName: model.owner?.name,
      updatedAtMs: workspaceTime(model.updatedAt),
    );
  }

  WorkspaceDetail knowledge(WorkspaceKnowledgeDetail knowledge) {
    final summary = knowledge.summary;
    return WorkspaceDetail(
      kind: WorkspaceKind.knowledge,
      knowledge: WorkspaceKnowledgeDto(
        id: summary.id,
        name: summary.name,
        description: summary.description,
        fileCount: knowledge.files.length,
        external: summary.isExternal,
        maxFileCount: summary.maxFileCount,
        maxFileSize: summary.maxFileSize,
      ),
      grants: _grants(summary.accessGrants),
      writeAccess: writable(summary.writeAccess, summary.userId),
      ownerName: summary.owner?.name,
      updatedAtMs: workspaceTime(summary.updatedAt),
    );
  }

  WorkspaceDetail prompt(WorkspacePromptSummary prompt) => WorkspaceDetail(
    kind: WorkspaceKind.prompts,
    prompt: WorkspacePromptDto(
      id: prompt.id,
      command: prompt.command,
      name: prompt.name,
      content: prompt.content,
      tags: prompt.tags,
      active: prompt.isActive,
      versionId: prompt.versionId,
    ),
    grants: _grants(prompt.accessGrants),
    writeAccess: writable(prompt.writeAccess, prompt.userId),
    ownerName: prompt.owner?.name,
    updatedAtMs: workspaceTime(prompt.updatedAt),
  );

  /// [sent] is the code a change was made with: Open WebUI leaves it out of
  /// its answer to a new tool, and a new or copied skill.
  WorkspaceDetail tool(
    WorkspaceToolSummary tool, {
    bool valves = false,
    bool userValves = false,
    String sent = '',
  }) => WorkspaceDetail(
    kind: WorkspaceKind.tools,
    tool: toolDto(
      id: tool.id,
      name: tool.name,
      meta: tool.meta,
      content: tool.content ?? sent,
      specs: tool.specs,
      hasValves: valves,
      hasUserValves: userValves,
      active: tool.isActive,
    ),
    grants: _grants(tool.accessGrants),
    writeAccess: writable(tool.writeAccess, tool.userId),
    ownerName: tool.owner?.name,
    updatedAtMs: workspaceTime(tool.updatedAt),
  );

  WorkspaceDetail skill(WorkspaceSkillSummary skill, {String sent = ''}) =>
      WorkspaceDetail(
        kind: WorkspaceKind.skills,
        skill: WorkspaceSkillDto(
          id: skill.id,
          name: skill.name,
          description: skill.description ?? '',
          content: skill.content ?? sent,
          active: skill.isActive,
        ),
        grants: _grants(skill.accessGrants),
        writeAccess: writable(skill.writeAccess, skill.userId),
        ownerName: skill.owner?.name,
        updatedAtMs: workspaceTime(skill.updatedAt),
      );

  WorkspaceToolDto toolDto({
    required String id,
    required String name,
    required Map<String, dynamic> meta,
    required String content,
    required List<Map<String, dynamic>> specs,
    bool hasValves = false,
    bool hasUserValves = false,
    bool? active,
  }) {
    final required = WorkspaceToolContent.requiredServerVersion(content);
    final meets = WorkspaceToolContent.meetsRequiredVersion(
      required: required,
      current: _container.read(workspaceServerVersionProvider),
    );
    return WorkspaceToolDto(
      id: id,
      name: name,
      description: meta['description']?.toString() ?? '',
      content: content,
      functions: <String>[
        for (final spec in specs)
          if (spec['name'] != null) spec['name'].toString(),
      ],
      hasValves: hasValves,
      hasUserValves: hasUserValves,
      requiresServerVersion: meets ? null : required,
      active: active,
    );
  }

  static List<WorkspaceGrant> _grants(List<WorkspaceAccessGrant> grants) => [
    for (final g in grants)
      WorkspaceGrant(
        principalType: g.principalType.name,
        principalId: g.principalId,
        write: g.permission == WorkspaceGrantPermission.write,
      ),
  ];

  bool get admin => _container.read(currentUserProvider2)?.role == 'admin';

  /// Open WebUI reports `write_access` only on newer servers; the owner and
  /// an admin may always write.
  bool writable(bool writeAccess, String ownerId) =>
      writeAccess ||
      admin ||
      ownerId == _container.read(currentUserProvider2)?.id;
}
