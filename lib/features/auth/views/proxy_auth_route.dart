import 'package:flutter/widgets.dart';

import 'proxy_auth_page.dart';
import 'server_connection_page.dart';

/// The sign-in proxy route's page, for the config the route was opened
/// with. The router builds a route again without its `extra` when it
/// refreshes; the page it opened with stays, and so does the host that
/// waits for its answer ([ProxyAuthConfig.onFinished]).
class ProxyAuthRoute extends StatefulWidget {
  const ProxyAuthRoute({super.key, this.config});

  final ProxyAuthConfig? config;

  @override
  State<ProxyAuthRoute> createState() => _ProxyAuthRouteState();
}

class _ProxyAuthRouteState extends State<ProxyAuthRoute> {
  ProxyAuthConfig? _config;

  @override
  void initState() {
    super.initState();
    _config = widget.config;
  }

  @override
  Widget build(BuildContext context) {
    final config = _config;
    // Opened with no config: nothing to sign in to.
    return config == null
        ? const ServerConnectionPage()
        : ProxyAuthPage(config: config);
  }
}
