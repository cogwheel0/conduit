import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/admin/openwebui_admin_users.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';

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
