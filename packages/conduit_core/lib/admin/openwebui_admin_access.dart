import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/admin/openwebui_admin_permissions.dart';
import 'package:conduit_core/admin/openwebui_admin_users.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/server_version_compat.dart';

/// The role an admin call learned from `/api/v1/auths/`, for the session it
/// learned it in ([openWebUiAuthSessionEpochProvider]).
final class OpenWebUiObservedRole {
  const OpenWebUiObservedRole(this.session, this.role);

  final Object session;
  final String? role;
}

/// The last role an admin call learned in this session, so a demotion seen
/// by the admin panel takes the panel away at once, before the session's
/// own user record is read again.
final openWebUiObservedRoleProvider =
    NotifierProvider<OpenWebUiObservedRoleNotifier, OpenWebUiObservedRole?>(
      OpenWebUiObservedRoleNotifier.new,
    );

final class OpenWebUiObservedRoleNotifier
    extends Notifier<OpenWebUiObservedRole?> {
  @override
  OpenWebUiObservedRole? build() => null;

  /// Records [role], learned in [session].
  void observe(Object session, String? role) =>
      state = OpenWebUiObservedRole(session, role);
}

/// Whether the account in use may open the admin panel: an Open WebUI
/// account in charge whose role is admin, by the latest of the session's
/// user record and what an admin call learned in this same session.
final openWebUiAdminPanelOfferedProvider = Provider<bool>((ref) {
  if (!ref.watch(openWebUiAccountAvailableProvider)) return false;
  final session = ref.watch(openWebUiAuthSessionEpochProvider);
  final observed = ref.watch(openWebUiObservedRoleProvider);
  final role = observed != null && identical(observed.session, session)
      ? observed.role
      : ref.watch(currentUserProvider2)?.role;
  return openWebUiAdminPanelOffered(role: role);
});

/// Whether the admin panel offers groups: to an admin, unless a config
/// known to be [activeServerId]'s reports a version older than
/// [ServerVersionCompat.adminGroupsVersion]. A version not read yet, read
/// for another server, or not understood doesn't hide them (as the app's
/// other version gates fail open); one that arrives later decides.
bool openWebUiAdminGroupsOffered({
  required bool panel,
  required String? activeServerId,
  required String? configServerId,
  required String? version,
}) {
  if (!panel) return false;
  if (activeServerId == null || configServerId != activeServerId) return true;
  return ServerVersionCompat.isAtLeast(
    version,
    ServerVersionCompat.adminGroupsVersion,
  );
}

/// Whether a group change that takes edit access away (a parent move, a
/// member's removal, a group's deletion) also unassigns folder tasks from
/// the people who lose it: on a server known, by a config read for
/// [activeServerId], to be [ServerVersionCompat.groupChangeUnassignsTasksVersion]
/// or newer. Null when that isn't known (no config read for this server,
/// or a version this app can't read): unlike the gates that fail open, the
/// caller then says nothing, so no sentence claims what an older server
/// doesn't do.
bool? openWebUiGroupChangesUnassignTasks({
  required String? activeServerId,
  required String? configServerId,
  required String? version,
}) {
  if (activeServerId == null || configServerId != activeServerId) return null;
  return ServerVersionCompat.knownAtLeast(
    version,
    ServerVersionCompat.groupChangeUnassignsTasksVersion,
  );
}

/// [openWebUiGroupChangesUnassignTasks] for the account in use.
final openWebUiGroupChangesUnassignTasksProvider = Provider<bool?>((ref) {
  final config = ref.watch(backendConfigProvider).asData?.value;
  return openWebUiGroupChangesUnassignTasks(
    activeServerId: ref.watch(activeServerProvider).asData?.value?.id,
    configServerId: config?.serverId,
    version: config?.version,
  );
});

/// The permission switches hidden with their server feature, for the
/// account in use ([openWebUiPermissionsHidden]).
final openWebUiPermissionsHiddenProvider = Provider<Set<(String, String)>>(
  (ref) => openWebUiPermissionsHidden(
    config: settledServerAnswer<BackendConfig?>(
      ref.watch(backendConfigProvider),
    ),
    activeServerId: ref.watch(activeServerProvider).asData?.value?.id,
  ),
);

/// [openWebUiAdminGroupsOffered] for the account in use.
final openWebUiAdminGroupsOfferedProvider = Provider<bool>((ref) {
  final config = settledServerAnswer(ref.watch(backendConfigProvider));
  return openWebUiAdminGroupsOffered(
    panel: ref.watch(openWebUiAdminPanelOfferedProvider),
    activeServerId: ref.watch(activeServerProvider).asData?.value?.id,
    configServerId: config?.serverId,
    version: config?.version,
  );
});
