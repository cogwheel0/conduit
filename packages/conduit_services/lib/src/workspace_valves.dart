import 'package:conduit_core/features/workspace/models/workspace_resources.dart';
import 'package:conduit_core/features/workspace/providers/workspace_providers.dart';
import 'package:conduit_core/utils/first_failure.dart';

extension WorkspaceToolValves on WorkspaceTools {
  /// The form for the settings of the tool [id], none where it has none, and
  /// what they are now: everybody's, or the [user]'s own.
  Future<(WorkspaceValveSpec?, Map<String, dynamic>)> valvesOf(
    String id, {
    required bool user,
  }) =>
      (user
              ? (userToolValvesSpec(id), userToolValves(id))
              : (toolValvesSpec(id), toolValves(id)))
          .wait
          .orFirstFailure;
}
