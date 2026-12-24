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
  /// The account in use, the last one known.
  String? _inUse;

  /// The account the page is for.
  String? _account;

  /// How often another account took the page over.
  int _taken = 0;

  @override
  void initState() {
    super.initState();
    _inUse = ref.read(settledActiveAccountIdProvider);
    _account = widget.serverConfig?.id ?? _inUse;
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(settledActiveAccountIdProvider, (_, now) {
      if (now == null) return;
      // Read for the first time, it is no other account; and a server added
      // becomes the account in use with its first sign-in.
      final another = _inUse != null && now != _inUse && now != _account;
      _inUse = now;
      if (another) {
        setState(() {
          _taken++;
          _account = now;
        });
      } else {
        _account ??= now;
      }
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
