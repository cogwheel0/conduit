import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show HermesConfigController;

/// Finds the saved connection an open Hermes session belongs to.
///
/// A connection's identity changes with its credentials, so that what they
/// vouched for is asked again. Its sessions stay where they are: a chat opened
/// before the change is still that connection's, as long as the connection
/// names the same server and profile.
final class HermesSessionOwners {
  final Map<String, HermesConnectionProfile> _earlier = {};

  /// Called with [profile] before an edit gives it another identity.
  void beforeEdit(HermesConnectionProfile profile) {
    final identity = HermesConfigController.connectionIdentityFor(profile);
    if (identity != null) _earlier[identity] = profile;
  }

  /// The one of [saved] a session opened under [identity] is on, or null.
  HermesConnectionProfile? ownerOf(
    String identity,
    Iterable<HermesConnectionProfile> saved,
  ) {
    final earlier = _earlier[identity];
    for (final profile in saved) {
      if (HermesConfigController.connectionIdentityFor(profile) == identity ||
          (earlier != null && _sameGateway(profile, earlier))) {
        return profile;
      }
    }
    return null;
  }

  static bool _sameGateway(
    HermesConnectionProfile a,
    HermesConnectionProfile b,
  ) =>
      a.id == b.id &&
      a.desktopProfile == b.desktopProfile &&
      HermesConfigController.connectionEndpoint(a.baseUrl) ==
          HermesConfigController.connectionEndpoint(b.baseUrl);
}
