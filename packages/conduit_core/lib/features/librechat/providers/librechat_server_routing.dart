import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        endStoppedLibreChatRunsOnProvider,
        libreChatRepliesRunProvider,
        stopLibreChatRunsOnProvider;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_probe.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart'
    show routerOnceLibreChatSaved;
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleRouterProvider;
import 'package:conduit_core/features/tailscale/services/saved_servers_always_marker.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show alwaysRefusalIn;
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart'
    show TailscaleRouter;

/// What changing how a LibreChat server is reached came to.
enum LibreChatRoutingOutcome {
  /// Saved: every account on the server is reached so from now on.
  saved,

  /// Not saved: a reply is being written there, and nobody has agreed to
  /// stop it. Ask, then save again with `stopReplies`.
  replyRunning,

  /// Not saved: the editor was left.
  left,

  /// Not saved: nothing answered that way, or the server was too busy.
  unreachable,

  /// Not saved: something else answered there.
  notLibreChat,

  /// Not saved: the account is not saved here any more.
  accountGone,
}

/// Reaches the server of LibreChat account [accountId] by [routing] from now
/// on, for every account on it, once it has answered that way.
///
/// The check goes the way the server is reached once saved; everything else
/// keeps the saved routing until then. A server set to Always that Tailscale
/// cannot reach now fails with its refusal. The session is made anew over
/// the new route, ending a reply still arriving, and one of another server
/// at its host and port when the router ends that connection too: with
/// [stopReplies], once the user has agreed to that, each such reply as this
/// writes is stopped, one begun since too; without, none is and nothing is
/// saved ([LibreChatRoutingOutcome.replyRunning]). An editor left before the
/// write begins saves nothing ([stillWanted]).
Future<LibreChatRoutingOutcome> saveLibreChatRouting(
  ProviderContainer container, {
  required String accountId,
  required ServerTailscaleRouting routing,
  bool stopReplies = false,
  bool Function()? stillWanted,
}) async {
  final registry = await container.read(libreChatRegistryProvider.future);
  final saved = registry.byId(accountId)?.server;
  if (saved == null) return LibreChatRoutingOutcome.accountGone;
  final onServer = registry.accounts.where(
    (account) => account.server.baseUrl == saved.baseUrl,
  );
  // One that could not be read may still hold the server at Always.
  final heldAlways =
      SavedServersAlwaysMarker.alwaysUrlsReadInPart(
        registry,
      )?.contains(saved.baseUrl) ??
      false;
  if (onServer.every((a) => a.server.tailscaleRouting == routing) &&
      (routing == ServerTailscaleRouting.always || !heldAlways)) {
    return LibreChatRoutingOutcome.saved;
  }
  final server = saved.withRouting(routing);
  TailscaleRouter onceSaved() => routerOnceLibreChatSaved(
    container.read,
    baseUrl: server.baseUrl,
    routing: routing,
  );
  switch (await probeLibreChatServer(
    server,
    adapter: container.read(libreChatHttpAdapterProvider),
    routerFor: onceSaved,
  )) {
    case LibreChatProbeFound():
      break;
    case LibreChatProbeNotLibreChat() || LibreChatProbeNeedsHttps():
      return LibreChatRoutingOutcome.notLibreChat;
    case LibreChatProbeUnreachable(:final error):
      if (alwaysRefusalIn(error) case final refusal?) throw refusal;
      return LibreChatRoutingOutcome.unreachable;
  }
  final now = container.read(libreChatRegistryProvider).value ?? registry;
  var outcome = LibreChatRoutingOutcome.saved;
  var affected = const <String>[];
  bool mayWrite(LibreChatRegistry current) {
    // Another server at this host and port loses its connection too when the
    // router ends every direct one there.
    final ending = container
        .read(tailscaleRouterProvider)
        .directConnectionsEndedBy(onceSaved());
    affected = [
      for (final account in current.accounts)
        if (account.server.baseUrl == server.baseUrl ||
            ending.any(account.server.owns))
          account.id,
    ];
    if (current.byId(accountId)?.server.baseUrl != server.baseUrl) {
      outcome = LibreChatRoutingOutcome.accountGone;
    } else if (!(stillWanted?.call() ?? true)) {
      outcome = LibreChatRoutingOutcome.left;
    } else if (container.read(libreChatRepliesRunProvider)(affected)) {
      if (stopReplies) {
        container.read(stopLibreChatRunsOnProvider)(affected);
      } else {
        outcome = LibreChatRoutingOutcome.replyRunning;
      }
    }
    return outcome == LibreChatRoutingOutcome.saved;
  }

  // Asked now, so a reply is told to stop while its connection is there, and
  // again as this writes, of the accounts it writes: the write waits for its
  // turn and for storage.
  if (mayWrite(now)) {
    await container
        .read(libreChatRegistryProvider.notifier)
        .setRouting(server.baseUrl, routing, mayWrite: mayWrite);
    if (outcome == LibreChatRoutingOutcome.saved && stopReplies) {
      container.read(endStoppedLibreChatRunsOnProvider)(affected);
    }
  }
  return outcome;
}
