import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';

/// Why an answer to a card, sent under [refusingAlways], didn't go out, in
/// words: its server is set to Always use Tailscale, which can't take it now.
/// Null when [error] is another failure.
String? tailscaleHeldAnswerText(AppLocalizations l10n, Object error) =>
    whenAlwaysRefused(
      error,
      notConnected: l10n.tailscaleAlwaysNotConnected,
      notInBuild: l10n.tailscaleAlwaysNotInBuild,
      noRoute: l10n.tailscaleAlwaysNoRoute,
      notAllowed: l10n.tailscaleNotAllowed,
      listUnread: l10n.savedServersUnread,
    );
