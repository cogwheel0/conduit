import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';

import 'made_item.dart';

/// What a tap on a note or a canvas in an answer does for the account in use.
final madeItemOpeningProvider = Provider<MadeItemOpening>((ref) {
  final server = ref.watch(
    apiServiceProvider.select((api) => api?.serverConfig),
  );
  return MadeItemOpening(
    notes: ref.watch(notesFeatureEnabledProvider),
    // The tailnet a server set to Always is on is the app's own.
    webClient:
        server == null ||
            server.tailscaleRouting == ServerTailscaleRouting.always
        ? null
        : Uri.parse(server.url),
  );
});
