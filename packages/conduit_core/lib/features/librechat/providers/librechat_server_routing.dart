import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show libreChatRepliesRunProvider, stopAllLibreChatRunsProvider;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_probe.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_overrides_sync.dart'
    show routerOnceLibreChatSaved;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show alwaysRefusalIn;
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart'
    show TailscaleRouter;

/// What routes the requests that check [server], or sign in to it, before the
/// Tailscale routing picked for it is saved: the app's router as if it were saved
/// already. Null for a server with no account here, which the app's own
/// router carries.
TailscaleRouter Function()? libreChatCheckRouter(
  ProviderContainer container,
  LibreChatRegistry registry,
  LibreChatServer server,
) => registry.accounts.any((a) => a.server.baseUrl == server.baseUrl)
    ? () => routerOnceLibreChatSaved(
        container.read,
        baseUrl: server.baseUrl,
        routing: server.tailscaleRouting,
      )
    : null;

/// What changing how a LibreChat server is reached came to.
enum LibreChatRoutingOutcome {
  /// Saved: every account on the server is reached so from now on.
  saved,

  /// Not saved: a reply still being written was not to be stopped, or the
  /// editor was left.
  declined,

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
/// the new route, ending a reply still arriving: that is asked first
/// ([confirmStoppingReply]). An editor left meanwhile saves nothing
/// ([stillWanted]).
Future<LibreChatRoutingOutcome> saveLibreChatRouting(
  ProviderContainer container, {
  required String accountId,
  required ServerTailscaleRouting routing,
  required Future<bool> Function() confirmStoppingReply,
  bool Function()? stillWanted,
}) async {
  final registry = await container.read(libreChatRegistryProvider.future);
  final saved = registry.byId(accountId)?.server;
  if (saved == null) return LibreChatRoutingOutcome.accountGone;
  final onServer = registry.accounts.where(
    (account) => account.server.baseUrl == saved.baseUrl,
  );
  if (onServer.every((a) => a.server.tailscaleRouting == routing)) {
    return LibreChatRoutingOutcome.saved;
  }
  final server = saved.withRouting(routing);
  switch (await probeLibreChatServer(
    server,
    adapter: container.read(libreChatHttpAdapterProvider),
    routerFor: libreChatCheckRouter(container, registry, server),
  )) {
    case LibreChatProbeFound():
      break;
    case LibreChatProbeNotLibreChat():
      return LibreChatRoutingOutcome.notLibreChat;
    case LibreChatProbeUnreachable(:final error):
      if (alwaysRefusalIn(error) case final refusal?) throw refusal;
      return LibreChatRoutingOutcome.unreachable;
  }
  final now = container.read(libreChatRegistryProvider).value;
  final affected = [
    for (final account in (now ?? registry).accounts)
      if (account.server.baseUrl == server.baseUrl) account.id,
  ];
  if (!affected.contains(accountId)) return LibreChatRoutingOutcome.accountGone;
  bool left() => !(stillWanted?.call() ?? true);
  if (left()) return LibreChatRoutingOutcome.declined;
  if (container.read(libreChatRepliesRunProvider)(affected)) {
    if (!await confirmStoppingReply() || left()) {
      return LibreChatRoutingOutcome.declined;
    }
    container.read(stopAllLibreChatRunsProvider)();
  }
  await container
      .read(libreChatRegistryProvider.notifier)
      .setRouting(server.baseUrl, routing);
  return LibreChatRoutingOutcome.saved;
}
