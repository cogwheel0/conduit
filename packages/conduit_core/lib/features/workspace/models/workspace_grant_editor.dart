import 'package:conduit_core/features/sharing/models/resource_access.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/features/workspace/models/workspace_grants.dart';
import 'package:conduit_core/navigation/routes.dart';

/// Permissions are read again on each action. A picker or menu can outlive
/// the permissions it was drawn with.
final class WorkspaceGrantRules {
  const WorkspaceGrantRules({
    required this.section,
    required this.users,
    required this.groups,
    this.readOnly = false,
    this.saving = false,
    this.write = true,
    this.visibility = true,
    this.open = false,
  });

  factory WorkspaceGrantRules.workspace(
    WorkspaceCapabilities capabilities,
    WorkspaceSection section, {
    bool readOnly = false,
    bool saving = false,
  }) => WorkspaceGrantRules(
    section: section.capabilities(capabilities),
    users: capabilities.allowUserGrants,
    groups: capabilities.allowGroupGrants,
    readOnly: readOnly,
    saving: saving,
  );

  factory WorkspaceGrantRules.resource(
    WorkspaceCapabilities capabilities,
    ResourceAccessSnapshot snapshot,
  ) {
    final sharing = switch (snapshot.kind) {
      ResourceKind.chat => capabilities.chats,
      ResourceKind.folder => capabilities.folders,
      ResourceKind.note => capabilities.notes,
    };
    return WorkspaceGrantRules(
      section: sharing.section,
      users: sharing.allowUserGrants,
      groups: sharing.allowGroupGrants,
      readOnly: !snapshot.canEdit,
      write: snapshot.kind != ResourceKind.chat,
      visibility: snapshot.kind != ResourceKind.folder,
      open: snapshot.kind == ResourceKind.chat && sharing.shareOpenly,
    );
  }

  final WorkspaceSectionCapabilities section;
  final bool users;
  final bool groups;
  final bool readOnly;
  final bool saving;
  final bool write;
  final bool visibility;
  final bool open;

  bool get editable => section.share && !readOnly;
  bool get canEdit => editable && !saving;
  bool get canChooseServer => editable && visibility && section.sharePublicly;
  bool get canChooseLink => editable && visibility && open;

  bool canAdd(WorkspacePrincipalType type) =>
      canEdit && workspacePrincipalAllowed(type, users: users, groups: groups);

  bool canChoose(WorkspaceGeneralAccess access) =>
      canEdit &&
      switch (access) {
        WorkspaceGeneralAccess.restricted => visibility,
        WorkspaceGeneralAccess.server => canChooseServer,
        WorkspaceGeneralAccess.link => canChooseLink,
      };
}

bool workspacePrincipalAllowed(
  WorkspacePrincipalType type, {
  required bool users,
  required bool groups,
}) => switch (type) {
  WorkspacePrincipalType.user => users,
  WorkspacePrincipalType.group => groups,
  WorkspacePrincipalType.team => false,
};

bool _named(String id) => id.trim().isNotEmpty && id.trim() != '*';

/// User search is remote. Only the group directory is filtered by name here.
List<WorkspacePrincipalPreview> workspacePickerResults(
  Iterable<WorkspacePrincipalPreview> results, {
  required bool groups,
  required String query,
}) {
  final type = groups
      ? WorkspacePrincipalType.group
      : WorkspacePrincipalType.user;
  final needle = query.trim().toLowerCase();
  final seen = <String>{};
  return [
    for (final item in results)
      if (item.type == type &&
          _named(item.id) &&
          (!groups || item.name.toLowerCase().contains(needle)) &&
          seen.add(item.id))
        item,
  ];
}

/// The selection survives searches and tab changes, in check order.
final class WorkspacePrincipalSelection {
  final _picked = <String, WorkspacePrincipalPreview>{};

  Iterable<WorkspacePrincipalPreview> get values => _picked.values;
  bool contains(String key) => _picked.containsKey(key);

  void toggle(
    WorkspacePrincipalPreview item, {
    required bool users,
    required bool groups,
    required Set<String> existing,
  }) {
    final key = workspacePrincipalKey(item.type, item.id);
    if (!_named(item.id) ||
        existing.contains(key) ||
        !workspacePrincipalAllowed(item.type, users: users, groups: groups)) {
      return;
    }
    if (_picked.remove(key) == null) _picked[key] = item;
  }
}

enum WorkspaceGrantAction { view, edit, keep, remove }

/// Compare every requested permission, including the wildcard. Extra rows
/// from the server are fine. A write downgrade is partial even when nobody
/// was removed. Only an explicitly chosen chat audience is compared.
bool workspaceGrantsRetained(
  Iterable<WorkspaceAccessGrantInput> submitted,
  Iterable<WorkspaceAccessGrantInput> kept, {
  ResourceAudience? picked,
  ResourceAudience? audience,
}) =>
    (picked == null || picked == audience) &&
    workspaceGrantKeys(kept).containsAll(workspaceGrantKeys(submitted));

final class WorkspaceGrantEditor {
  WorkspaceGrantEditor(
    Iterable<WorkspaceAccessGrantInput> initial, {
    ResourceAudience? audience,
  }) : _audience = audience {
    adopt(initial);
  }

  late List<WorkspaceAccessGrantInput> _grants;
  late Set<String> _baselineKeys;
  late Map<String, bool> _baselineWrite;
  late WorkspaceGeneralAccess _baselineAccess;
  ResourceAudience? _audience;
  ResourceAudience? _picked;

  List<WorkspaceAccessGrantInput> get grants => _grants;
  ResourceAudience? get pickedAudience => _picked;
  Set<String> get existing => {
    for (final p in workspacePrincipalsInOrder(grants))
      workspacePrincipalKey(p.type, p.id),
  };

  void adopt(
    Iterable<WorkspaceAccessGrantInput> kept, {
    ResourceAudience? audience,
  }) {
    _grants = normalizeWorkspaceGrants(kept);
    _baselineKeys = workspaceGrantKeys(grants);
    _baselineWrite = {
      for (final principal in workspacePrincipalsInOrder(grants))
        workspacePrincipalKey(principal.type, principal.id): principal.canWrite,
    };
    if (_audience != null && audience != null) _audience = audience;
    _picked = null;
    _baselineAccess = access;
  }

  bool get edited {
    final keys = workspaceGrantKeys(grants);
    return keys.length != _baselineKeys.length ||
        !keys.containsAll(_baselineKeys) ||
        access != _baselineAccess;
  }

  WorkspaceGeneralAccess get access => switch (_picked ?? _audience) {
    ResourceAudience.private => WorkspaceGeneralAccess.restricted,
    ResourceAudience.public => WorkspaceGeneralAccess.server,
    ResourceAudience.open => WorkspaceGeneralAccess.link,
    null =>
      workspaceGrantsArePublic(grants)
          ? WorkspaceGeneralAccess.server
          : WorkspaceGeneralAccess.restricted,
  };

  bool choose(WorkspaceGrantRules rules, WorkspaceGeneralAccess next) {
    if (next == access ||
        !rules.canChoose(next) ||
        (next == WorkspaceGeneralAccess.link && _audience == null)) {
      return false;
    }
    if (_audience != null) {
      _picked = switch (next) {
        WorkspaceGeneralAccess.restricted => ResourceAudience.private,
        WorkspaceGeneralAccess.server => ResourceAudience.public,
        WorkspaceGeneralAccess.link => ResourceAudience.open,
      };
    }
    _grants = setWorkspacePublicGrant(
      grants,
      next == WorkspaceGeneralAccess.server,
    );
    return true;
  }

  bool add(WorkspaceGrantRules rules, WorkspacePrincipalType type, String id) {
    if (!_named(id) ||
        !rules.canAdd(type) ||
        existing.contains(workspacePrincipalKey(type, id))) {
      return false;
    }
    _grants = upsertWorkspacePrincipalGrant(grants, type, id);
    // Without Can edit, a recipient removed and added back regains the write
    // it held; only a new one is read-only.
    if (!rules.write &&
        _baselineWrite[workspacePrincipalKey(type, id)] == true) {
      _grants = setWorkspacePrincipalWrite(grants, type, id, true);
    }
    return true;
  }

  bool change(
    WorkspaceGrantRules rules,
    WorkspacePrincipalType type,
    String id,
    WorkspaceGrantAction action,
  ) {
    if (!rules.canEdit ||
        !_named(id) ||
        !existing.contains(workspacePrincipalKey(type, id))) {
      return false;
    }
    if (action == WorkspaceGrantAction.remove) {
      _grants = removeWorkspacePrincipal(grants, type, id);
      return true;
    }
    if (!rules.write || action == WorkspaceGrantAction.keep) return false;
    final write = action == WorkspaceGrantAction.edit;
    if (workspacePrincipalCanWrite(grants, type, id) == write) return false;
    _grants = setWorkspacePrincipalWrite(grants, type, id, write);
    return true;
  }

  /// A kind no longer offered can still be kept, edited or removed. An
  /// unsaved addition of that kind must be removed before submitting.
  bool canSubmit(WorkspaceGrantRules rules) {
    if (!rules.canEdit ||
        (access != _baselineAccess && !rules.canChoose(access))) {
      return false;
    }
    for (final principal in workspacePrincipalsInOrder(grants)) {
      final held =
          _baselineWrite[workspacePrincipalKey(principal.type, principal.id)];
      if (held == null && !rules.canAdd(principal.type)) return false;
      if (!rules.write && principal.canWrite != (held ?? false)) return false;
    }
    return true;
  }
}
