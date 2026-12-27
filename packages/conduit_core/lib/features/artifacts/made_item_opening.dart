import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';

import 'made_item.dart';

/// What a tap on a note or a canvas in an answer does for the account in use.
/// Decided again on every change of the router.
final madeItemOpeningProvider = Provider<MadeItemOpening>((ref) {
  final router = ref.watch(tailscaleRouterProvider);
  final changes = router.changes.listen((_) => ref.invalidateSelf());
  ref.onDispose(changes.cancel);
  final server = ref.watch(
    apiServiceProvider.select((api) => api?.serverConfig),
  );
  final address = server == null ? null : Uri.parse(server.url);
  // Through the app's own node, or refused until it is ready: either way not a
  // route the browser has.
  final reached =
      address != null &&
      router.decide(address, explicitOverride: server!.tailscaleRouting)
          is TailscaleDirectRoute;
  return MadeItemOpening(
    notes: ref.watch(notesFeatureEnabledProvider),
    webClient: reached ? address : null,
  );
});
