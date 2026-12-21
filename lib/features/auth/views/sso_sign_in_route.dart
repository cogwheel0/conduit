import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:flutter/widgets.dart';

import 'openwebui_web_sign_in_page.dart';
import 'sso_auth_page.dart';

/// The in-app SSO route's page: Open WebUI's own page on a server that said
/// 0.14.2 or later, and the page that reads the token on one that said an
/// earlier version. On a server that has said none, the server's page asks
/// the core first, and the older page takes over only when the core finds
/// no such sign-in there, as the Mac's window does.
///
/// Chosen once, with the server the route was opened for. The router builds
/// a route again without its `extra` after a redirect, and a choice made on
/// every build then swapped the page mid sign-in: the server's page went,
/// ending its request, and the older page loaded `/auth` in its place.
class OpenWebUiSsoRoute extends StatefulWidget {
  const OpenWebUiSsoRoute({super.key, this.serverConfig});

  final ServerConfig? serverConfig;

  @override
  State<OpenWebUiSsoRoute> createState() => _OpenWebUiSsoRouteState();
}

class _OpenWebUiSsoRouteState extends State<OpenWebUiSsoRoute> {
  late final ServerConfig? _server = widget.serverConfig;
  late final bool _versionSaid =
      _server != null &&
      (OpenWebUiServerVersions.withSessions(_server.url) ||
          OpenWebUiServerVersions.beforeSessions(_server.url));
  late bool _serverPage =
      _server != null && !OpenWebUiServerVersions.beforeSessions(_server.url);

  @override
  Widget build(BuildContext context) {
    final server = _server;
    return _serverPage && server != null
        ? OpenWebUiWebSignInPage(
            serverConfig: server,
            onUnsupported: _versionSaid
                ? null
                : () {
                    if (mounted) setState(() => _serverPage = false);
                  },
          )
        : SsoAuthPage(serverConfig: server);
  }
}
