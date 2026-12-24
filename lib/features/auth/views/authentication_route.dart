import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show settledActiveAccountIdProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'authentication_page.dart';

/// The sign-in route's page, which belongs to one account: the server the
/// route was opened to add, else the account in use. Another account taken into
/// use gets a page of its own, so nothing typed for one server, and nothing the
/// server said of itself, reaches another's.
class AuthenticationRoute extends ConsumerStatefulWidget {
  const AuthenticationRoute({
    super.key,
    this.serverConfig,
    this.backendConfig,
    this.browserSignIn,
  });

  final ServerConfig? serverConfig;
  final BackendConfig? backendConfig;
  final BrowserSignInConfig? browserSignIn;

  @override
  ConsumerState<AuthenticationRoute> createState() =>
      _AuthenticationRouteState();
}

class _AuthenticationRouteState extends ConsumerState<AuthenticationRoute> {
  late String? _account =
      widget.serverConfig?.id ?? ref.read(settledActiveAccountIdProvider);

  /// How often another account took the page over.
  int _taken = 0;

  @override
  Widget build(BuildContext context) {
    ref.listen(settledActiveAccountIdProvider, (_, now) {
      // A server added becomes the account in use with its first sign-in.
      if (now == null || now == _account) return;
      setState(() {
        if (_account != null) _taken++;
        _account = now;
      });
    });
    final asOpened = _taken == 0;
    return AuthenticationPage(
      key: ValueKey(_taken),
      serverConfig: asOpened ? widget.serverConfig : null,
      backendConfig: asOpened ? widget.backendConfig : null,
      browserSignIn: asOpened ? widget.browserSignIn : null,
    );
  }
}
