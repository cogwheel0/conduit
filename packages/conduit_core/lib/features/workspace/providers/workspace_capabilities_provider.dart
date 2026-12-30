import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/providers/workspace_session.dart';

final workspaceCapabilitiesProvider = FutureProvider<WorkspaceCapabilities>((
  ref,
) {
  if (ref.watch(reviewerModeProvider)) {
    return WorkspaceCapabilities.none;
  }
  // The workspace is Open WebUI's. With another backend in charge, no Open
  // WebUI role -- an admin's least of all -- opens it.
  if (ref.watch(primaryAccountKindProvider) != PrimaryAccountKind.openWebUi) {
    return WorkspaceCapabilities.none;
  }

  final user = ref.watch(currentUserProvider2);
  if (user?.role == 'admin') {
    return WorkspaceCapabilities.all;
  }

  final session = WorkspaceSessionIdentity.watchNullable(ref);
  if (user == null || session == null) {
    return WorkspaceCapabilities.none;
  }

  // At once, so that what was offered stays while the server is asked. Not
  // watched while it is waited for: it changes with what is waited for, which
  // would cut this short.
  if (ref.read(accountPermissionsProvider) case final known?) {
    ref.watch(accountPermissionsProvider);
    return WorkspaceCapabilities.fromPermissions(known);
  }
  return _readCapabilities(ref, session);
});

Future<WorkspaceCapabilities> _readCapabilities(
  Ref ref,
  WorkspaceSessionIdentity session,
) async {
  try {
    // Built again after a failure (Riverpod's retry, the pages' Retry), it
    // asks the server again: the shared answer keeps its failure.
    if (ref.read(userPermissionsProvider).hasError) {
      await ref.read(userPermissionsRereadsProvider).changed();
    }
    final permissions = await ref.watch(userPermissionsProvider.future);
    session.ensureCurrent(ref);
    return WorkspaceCapabilities.fromPermissions(permissions);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'capabilities-fetch-failed',
      scope: 'workspace/capabilities',
      error: error,
      stackTrace: stackTrace,
    );
    Error.throwWithStackTrace(error, stackTrace);
  }
}
