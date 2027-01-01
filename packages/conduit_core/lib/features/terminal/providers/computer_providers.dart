import 'package:riverpod/riverpod.dart';
import 'package:conduit_core/services/settings_service.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider, selectedModelProvider;

import '../controllers/computer_viewer.dart';
import '../controllers/terminal_controller_gateways.dart';
import '../models/computer_models.dart';
import '../models/terminal_models.dart';
import '../services/computer_port_access.dart';
import '../services/computer_service.dart';
import 'chat_terminals.dart';
import 'terminal_providers.dart';

final computerServiceProvider = FutureProvider.autoDispose<ComputerService?>((
  ref,
) async {
  if (!ref.watch(computerEnabledProvider)) return null;
  final scope = ref.watch(terminalSessionScopeIdProvider);
  // Browser tabs belong to a saved chat. Never attach a draft to the unscoped
  // terminal's last tab, which may belong to a different conversation.
  if (!isSavedTerminalChatScopeId(scope) ||
      selectedTerminalIdForChat(ref.watch) == null) {
    return null;
  }
  final terminal = ref.watch(terminalServiceProvider);
  if (terminal == null) return null;
  // The list of terminals is read again whenever the connection comes back. A
  // machine that is still the same keeps its service, and its open page.
  await ref.watch(terminalSelectedServerProvider.selectAsync(_machine));
  final server = await ref.read(terminalSelectedServerProvider.future);
  if (server == null) return null;
  return ComputerService(terminal, server, scope);
});

/// What of [server] a [ComputerService] goes by.
Object? _machine(TerminalServerInfo? server) => server == null
    ? null
    : (
        server.kind,
        server.selectionId,
        server.baseUrl,
        server.systemServerId,
        server.systemRoot,
        server.apiKey,
        server.requiresSavedChatContext,
        server.requiresModelContext,
        server.modelId,
      );

final computerCapabilitiesProvider =
    FutureProvider.autoDispose<ComputerCapabilities>((ref) async {
      // The same machine can offer something else since. What it offered
      // stands until it has answered.
      ref.listen(terminalsChangedProvider, (_, _) => ref.invalidateSelf());
      final service = await ref.watch(computerServiceProvider.future);
      return service == null
          ? const ComputerCapabilities()
          : service.capabilities();
    });

/// Input is only enabled once the current response has stopped on the server.
/// A shared chat's other participant cannot be stopped by this account.
final computerTakeControlProvider = Provider<Future<bool> Function()>((ref) {
  return () async {
    final userId = ref.read(currentUserProvider2)?.id;
    if (ref
        .read(chatMessagesProvider)
        .any(
          (message) => message.isStreaming && !message.isWrittenBy(userId),
        )) {
      return false;
    }
    final accepted = await stopOpenWebUiMainResponse(ref);
    return accepted &&
        ref.mounted &&
        !ref.read(chatMessagesProvider).any((message) => message.isStreaming);
  };
});

final computerEnabledProvider = Provider<bool>(
  (ref) => ref.watch(
    appSettingsProvider.select((settings) => settings.computerEnabled),
  ),
);

final computerAvailableProvider = Provider<bool>((ref) {
  if (!ref.watch(computerEnabledProvider)) return false;
  final service = ref.watch(computerServiceProvider);
  final capabilities = ref.watch(computerCapabilitiesProvider);
  return !service.isLoading &&
      !service.hasError &&
      service.value != null &&
      // Another machine's, where it is not only asked again.
      !capabilities.isReloading &&
      capabilities.hasValue &&
      !capabilities.hasError &&
      capabilities.value?.available == true;
});

/// The account's terminal ports in the Computer page: each port's tab, one
/// open of a port at a time, and the Computer setting's rule for them. A new
/// one for each account session, so nothing of the last account's is
/// watched again.
final computerPortAccessProvider = Provider<ComputerPortAccess>((ref) {
  ref.watch(openWebUiAuthSessionEpochProvider);
  // Read when asked, as nothing need listen to this provider: a listener of
  // its own would be paused then, and its answer stale. The last account's
  // answers off.
  return ComputerPortAccess(
    settingOn: () => ref.mounted && ref.read(computerEnabledProvider),
  );
});

/// What a port's Computer page was opened for, and must still be for
/// anything more to go to the machine for it: the account session, the
/// Terminal tab's scope, the terminal selected there and, for one made per
/// model, the model it is used for (another model is another machine).
typedef ComputerPortTarget = ({
  Object account,
  String scope,
  String? terminal,
  String? model,
});

/// [ComputerPortTarget] as the app has it now, for a terminal made per
/// model ([perModel]) or not: a change of model leaves any other's the same.
final computerPortTargetProvider = Provider.family<ComputerPortTarget, bool>(
  (ref, perModel) => (
    account: ref.watch(openWebUiAuthSessionEpochProvider),
    scope: ref.watch(terminalSessionScopeIdProvider),
    terminal: ref.watch(selectedTerminalIdProvider),
    model: perModel
        ? terminalModelId(
            ref.watch(selectedModelProvider.select((model) => model?.id)),
          )
        : null,
  ),
);

/// [port]'s Computer page, held to what its port was listed for
/// ([ComputerPortTarget]): the target as the app has it now, with the model
/// [port]'s machine was resolved for, so a page for a model the app has
/// already left never starts. Its tabs are the account's
/// ([computerPortAccessProvider]), and one it made is closed again only
/// while the account is the same.
ComputerViewerPort computerViewerPort(
  ProviderContainer container,
  TerminalComputerPort port,
) {
  final server = port.service.server;
  final perModel = server.requiresModelContext;
  final now = container.read(computerPortTargetProvider(perModel));
  final ComputerPortTarget target = (
    account: now.account,
    scope: now.scope,
    terminal: now.terminal,
    model: perModel ? server.modelId : null,
  );
  return ComputerViewerPort(
    access: container.read(computerPortAccessProvider),
    terminal: port.terminal,
    number: port.port,
    live: () => container.read(computerPortTargetProvider(perModel)) == target,
    sameAccount: () => identical(
      container.read(openWebUiAuthSessionEpochProvider),
      target.account,
    ),
  );
}
