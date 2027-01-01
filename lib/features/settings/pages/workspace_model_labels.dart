import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/workspace/editor/workspace_model_editor_state.dart';

/// What model capability [key] is called. A capability a newer server adds
/// reads as its key.
String workspaceModelCapabilityLabel(AppLocalizations l10n, String key) =>
    switch (key) {
      'vision' => l10n.workspaceModelCapabilityVision,
      'file_upload' => l10n.workspaceModelCapabilityFileUpload,
      'web_search' => l10n.webSearch,
      'image_generation' => l10n.imageGeneration,
      'code_interpreter' => l10n.codeInterpreter,
      'citations' => l10n.workspaceModelCapabilityCitations,
      'usage' => l10n.workspaceModelCapabilityUsage,
      _ => key,
    };

String workspaceRelationshipTitle(
  AppLocalizations l10n,
  WorkspaceModelRelationshipKind kind,
) => switch (kind) {
  WorkspaceModelRelationshipKind.knowledge => l10n.workspaceModelKnowledge,
  WorkspaceModelRelationshipKind.tools => l10n.workspaceModelTools,
  WorkspaceModelRelationshipKind.skills => l10n.workspaceModelSkills,
  WorkspaceModelRelationshipKind.filters => l10n.workspaceModelFilters,
  WorkspaceModelRelationshipKind.defaultFilters =>
    l10n.workspaceModelDefaultFilters,
  WorkspaceModelRelationshipKind.actions => l10n.workspaceModelActions,
};

String workspaceRelationshipSymbol(WorkspaceModelRelationshipKind kind) =>
    switch (kind) {
      WorkspaceModelRelationshipKind.knowledge => 'books.vertical',
      WorkspaceModelRelationshipKind.tools => 'wrench.and.screwdriver',
      WorkspaceModelRelationshipKind.skills => 'graduationcap',
      WorkspaceModelRelationshipKind.filters =>
        'line.3.horizontal.decrease.circle',
      WorkspaceModelRelationshipKind.defaultFilters => 'checklist',
      WorkspaceModelRelationshipKind.actions => 'bolt',
    };
