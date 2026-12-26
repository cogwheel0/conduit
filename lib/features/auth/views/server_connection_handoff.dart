part of 'server_connection_page.dart';

/// What the account sheet hands the connection page to carry on from.
///
/// With [authFlow], the sheet checked [config]'s server and the page goes
/// straight on to sign-in. Without, the page connects as it opens: to
/// [config], whose proxy wants its own sign-in, or else to the saved server
/// [serverId].
@immutable
class ServerConnectionHandoff {
  const ServerConnectionHandoff({
    this.config,
    this.authFlow,
    this.serverId,
    this.browserSignInClientId,
  }) : assert(authFlow == null || config != null),
       assert(config != null || serverId != null);

  final ServerConfig? config;
  final AuthFlowConfig? authFlow;
  final String? serverId;

  /// The client ID browser sign-in was turned on with, under Advanced, for
  /// [config]; null when it was left off.
  final String? browserSignInClientId;
}
