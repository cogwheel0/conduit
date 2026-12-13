import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:meta/meta.dart';

String _grantKey(
  WorkspacePrincipalType type,
  String id,
  WorkspaceGrantPermission permission,
) => '${type.name}:$id:${permission.name}';

String workspacePrincipalKey(WorkspacePrincipalType type, String id) =>
    '${type.name}:$id';

bool _isPublicGrant(WorkspaceAccessGrantInput grant) =>
    grant.principalType == WorkspacePrincipalType.user &&
    grant.principalId == '*';

/// Removes duplicate grants (same principal + permission) while preserving the
/// first-seen order. Empty principal ids are dropped.
List<WorkspaceAccessGrantInput> normalizeWorkspaceGrants(
  Iterable<WorkspaceAccessGrantInput> grants,
) {
  final map = <String, WorkspaceAccessGrantInput>{};
  for (final grant in grants) {
    if (grant.principalId.isEmpty) continue;
    map[_grantKey(
      grant.principalType,
      grant.principalId,
      grant.permission,
    )] = WorkspaceAccessGrantInput(
      principalType: grant.principalType,
      principalId: grant.principalId,
      permission: grant.permission,
    );
  }
  return List<WorkspaceAccessGrantInput>.unmodifiable(map.values);
}

/// The grants as `type:id:permission` keys, for comparing two grant lists
/// whatever their order or duplicates.
Set<String> workspaceGrantKeys(Iterable<WorkspaceAccessGrantInput> grants) => {
  for (final grant in grants)
    if (grant.principalId.isNotEmpty)
      _grantKey(grant.principalType, grant.principalId, grant.permission),
};

/// Public sharing is represented by a single wildcard user read grant.
bool workspaceGrantsArePublic(Iterable<WorkspaceAccessGrantInput> grants) =>
    grants.any(
      (grant) =>
          _isPublicGrant(grant) &&
          grant.permission == WorkspaceGrantPermission.read,
    );

/// Adds/removes the wildcard user read grant. Toggling on strips any other
/// wildcard grants first so the public flag is expressed by exactly one entry.
List<WorkspaceAccessGrantInput> setWorkspacePublicGrant(
  Iterable<WorkspaceAccessGrantInput> grants,
  bool isPublic,
) {
  final next = grants.where((grant) => !_isPublicGrant(grant)).toList();
  if (isPublic) {
    next.add(
      const WorkspaceAccessGrantInput(
        principalType: WorkspacePrincipalType.user,
        principalId: '*',
        permission: WorkspaceGrantPermission.read,
      ),
    );
  }
  return normalizeWorkspaceGrants(next);
}

/// Ensures a principal has (at minimum) a read grant.
List<WorkspaceAccessGrantInput> upsertWorkspacePrincipalGrant(
  Iterable<WorkspaceAccessGrantInput> grants,
  WorkspacePrincipalType type,
  String id,
) => normalizeWorkspaceGrants([
  ...grants,
  WorkspaceAccessGrantInput(
    principalType: type,
    principalId: id,
    permission: WorkspaceGrantPermission.read,
  ),
]);

/// Drops every grant (read and write) for a principal.
List<WorkspaceAccessGrantInput> removeWorkspacePrincipal(
  Iterable<WorkspaceAccessGrantInput> grants,
  WorkspacePrincipalType type,
  String id,
) => normalizeWorkspaceGrants(
  grants.where(
    (grant) => !(grant.principalType == type && grant.principalId == id),
  ),
);

bool workspacePrincipalCanWrite(
  Iterable<WorkspaceAccessGrantInput> grants,
  WorkspacePrincipalType type,
  String id,
) => grants.any(
  (grant) =>
      grant.principalType == type &&
      grant.principalId == id &&
      grant.permission == WorkspaceGrantPermission.write,
);

/// Sets the write flag for a principal. Enabling write also guarantees a read
/// grant; disabling write leaves the principal with read access.
List<WorkspaceAccessGrantInput> setWorkspacePrincipalWrite(
  Iterable<WorkspaceAccessGrantInput> grants,
  WorkspacePrincipalType type,
  String id,
  bool canWrite,
) {
  final next = grants
      .where(
        (grant) => !(grant.principalType == type && grant.principalId == id),
      )
      .toList();
  next.add(
    WorkspaceAccessGrantInput(
      principalType: type,
      principalId: id,
      permission: WorkspaceGrantPermission.read,
    ),
  );
  if (canWrite) {
    next.add(
      WorkspaceAccessGrantInput(
        principalType: type,
        principalId: id,
        permission: WorkspaceGrantPermission.write,
      ),
    );
  }
  return normalizeWorkspaceGrants(next);
}

/// A distinct principal referenced by the grant set (public wildcard excluded).
@immutable
class WorkspaceSharedPrincipal {
  const WorkspaceSharedPrincipal({
    required this.type,
    required this.id,
    required this.canWrite,
  });

  final WorkspacePrincipalType type;
  final String id;
  final bool canWrite;
}

/// Combine read and write rows in first-seen order for the protocol.
Iterable<WorkspaceSharedPrincipal> workspacePrincipalsInOrder(
  Iterable<WorkspaceAccessGrantInput> grants,
) {
  final seen = <String, WorkspaceSharedPrincipal>{};
  for (final grant in grants) {
    if (_isPublicGrant(grant)) continue;
    final key = workspacePrincipalKey(grant.principalType, grant.principalId);
    seen[key] = WorkspaceSharedPrincipal(
      type: grant.principalType,
      id: grant.principalId,
      canWrite:
          seen[key]?.canWrite == true ||
          grant.permission == WorkspaceGrantPermission.write,
    );
  }
  return seen.values;
}

/// Distinct, non-public principals ordered by id for a stable list.
List<WorkspaceSharedPrincipal> workspaceSharedPrincipals(
  Iterable<WorkspaceAccessGrantInput> grants,
) {
  final result = workspacePrincipalsInOrder(grants).toList()
    ..sort((a, b) => a.id.toLowerCase().compareTo(b.id.toLowerCase()));
  return List<WorkspaceSharedPrincipal>.unmodifiable(result);
}

/// The people and groups [submitted] gave access to that [kept] no longer
/// names: what a save asked for and the server did not keep.
List<WorkspaceSharedPrincipal> workspaceDroppedPrincipals(
  Iterable<WorkspaceAccessGrantInput> submitted,
  Iterable<WorkspaceAccessGrantInput> kept,
) {
  final keptKeys = {
    for (final principal in workspaceSharedPrincipals(kept))
      workspacePrincipalKey(principal.type, principal.id),
  };
  return [
    for (final principal in workspaceSharedPrincipals(submitted))
      if (!keptKeys.contains(
        workspacePrincipalKey(principal.type, principal.id),
      ))
        principal,
  ];
}

/// Who beyond the people and groups added can open a resource, as the
/// General access row offers it.
enum WorkspaceGeneralAccess {
  /// Only the owner and the people and groups added.
  restricted,

  /// Everyone with an account on the server (a `user` grant for `*`).
  server,

  /// Anyone with the link (a chat's `anyone` grant for `*`).
  link,
}

/// Keep an existing audience visible even when it can no longer be granted.
List<(WorkspaceGeneralAccess, bool)> workspaceGeneralOptions({
  required WorkspaceGeneralAccess current,
  required bool canChooseServer,
  required bool canChooseLink,
  required bool offersLink,
}) => [
  (WorkspaceGeneralAccess.restricted, true),
  (
    WorkspaceGeneralAccess.server,
    canChooseServer || current == WorkspaceGeneralAccess.server,
  ),
  if (offersLink)
    (
      WorkspaceGeneralAccess.link,
      canChooseLink || current == WorkspaceGeneralAccess.link,
    ),
];
