import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show TailscaleRefusalReason;

/// The title of a queued answer's card.
enum QueuedCardTitle { failed, offline, pending }

/// The line under it: why the answer waits, or did not go out.
enum QueuedCardLine {
  /// The message it follows is gone, so there is no Retry for a line to name.
  none,
  tailscaleNotInBuild,
  tailscaleNoRoute,
  tailscaleNotAllowed,
  tailscaleNotConnected,
  savedServersUnread,
  settingsUnread,

  /// The proxy in front of the server asks for its sign-in: that stands in
  /// place of Retry, which could not reach the server either.
  proxySignIn,

  /// The server takes messages at its https address only.
  httpsOnly,

  /// The account may not do this on its server.
  notAllowed,
  failed,
  offline,
  pending,
}

/// What its card offers beside Cancel.
enum QueuedCardButton {
  /// The message it follows is gone.
  none,
  retry,

  /// Moves the server's saved address to https, which sends the answer's
  /// request, in place of a Retry that http would only send on again.
  useHttps,

  /// Opens the page of the proxy that asks for its sign-in; what waited goes by
  /// itself then.
  signInToProxy,
}

/// What a queued answer's card says, and offers. The desktop and the native
/// iPhone page have the same rule over the protocol's `QueuedCompletionDto`;
/// the cases in `test/fixtures/transcript/queued_card.json` hold all of them
/// to it.
({QueuedCardTitle title, QueuedCardLine line, QueuedCardButton button})
queuedCard({
  required bool failed,
  required bool parentGone,
  required bool offline,
  required bool settingsUnread,
  required bool httpsOnly,
  required bool notAllowed,
  required bool proxyAsks,
  required TailscaleRefusalReason? alwaysRefused,
}) {
  if (parentGone) {
    return (
      title: QueuedCardTitle.failed,
      line: QueuedCardLine.none,
      button: QueuedCardButton.none,
    );
  }
  if (failed) {
    return (
      title: QueuedCardTitle.failed,
      line: settingsUnread
          ? QueuedCardLine.settingsUnread
          : notAllowed
          ? QueuedCardLine.notAllowed
          : QueuedCardLine.failed,
      button: QueuedCardButton.retry,
    );
  }
  // Nothing else can be reached until then, and what waited goes by itself.
  final proxySignIn = proxyAsks && alwaysRefused == null;
  final line = switch (alwaysRefused) {
    TailscaleRefusalReason.notInBuild => QueuedCardLine.tailscaleNotInBuild,
    TailscaleRefusalReason.noRoute => QueuedCardLine.tailscaleNoRoute,
    TailscaleRefusalReason.notAllowed => QueuedCardLine.tailscaleNotAllowed,
    TailscaleRefusalReason.savedServersUnread =>
      QueuedCardLine.savedServersUnread,
    _? => QueuedCardLine.tailscaleNotConnected,
    null when proxySignIn => QueuedCardLine.proxySignIn,
    null when offline => QueuedCardLine.offline,
    null when httpsOnly => QueuedCardLine.httpsOnly,
    null when settingsUnread => QueuedCardLine.settingsUnread,
    null => QueuedCardLine.pending,
  };
  return (
    title: offline && !proxySignIn
        ? QueuedCardTitle.offline
        : QueuedCardTitle.pending,
    line: line,
    button: switch (line) {
      QueuedCardLine.httpsOnly => QueuedCardButton.useHttps,
      QueuedCardLine.proxySignIn => QueuedCardButton.signInToProxy,
      _ => QueuedCardButton.retry,
    },
  );
}
