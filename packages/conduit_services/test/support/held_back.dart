import 'dart:io';

import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';

/// While [holding], refuses the requests that answer an approval as Tailscale's
/// own rule refuses those of a server set to Always; every other goes through,
/// the run's own stream too.
final class HoldsBack extends HttpOverrides {
  bool holding = false;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..findProxy = (uri) {
          if (holding && uri.path.contains('approval')) {
            throw witnessed(
              const TailscaleRouteRefused(
                TailscaleRefusalReason.needsLogin,
                always: true,
              ),
            );
          }
          return 'DIRECT';
        };
}

/// What a card put again says of it.
const heldBackArgs = {'reason': 'needsLogin', 'routing': 'always'};
