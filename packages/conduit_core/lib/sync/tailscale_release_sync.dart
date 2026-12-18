import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;

/// What a Tailscale refusal lifting does for sync (#1860), on the phone and
/// on the Mac alike: the account that owns the Chats tab pulls, and every
/// signed-in account's outbox (Open WebUI's, and LibreChat's, which drain
/// on their own) sends what the refusal held.
Future<void> syncAfterTailscaleRelease(
  T Function<T>(ProviderListenable<T> provider) read,
) async {
  final libreChat = read(libreChatSyncEngineProvider);
  await Future.wait<void>([
    read(primarySyncProvider).requestPull(reason: 'tailscale-ready'),
    read(syncEngineProvider.notifier).drainAfterTailscaleReady(),
    if (libreChat != null) libreChat.drainAfterTailscaleReady(),
  ]);
}
