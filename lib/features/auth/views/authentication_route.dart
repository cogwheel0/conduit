import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show settledActiveAccountIdProvider;
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show accountAdditionOriginProvider;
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

  /// Whether the route was opened to add a server.
  late final bool _adds;

  /// The account the addition began from, once it is in use again.
  String? _backTo;

  @override
  void initState() {
    super.initState();
    _adds = widget.serverConfig != null;
    _inUse = ref.read(settledActiveAccountIdProvider);
    _account = widget.serverConfig?.id ?? _inUse;
  }

  /// Whether [now] is in use only because the addition is being left. The page
  /// goes on to the chat then, so it stays the one it is, unless [now] has to
  /// sign in.
  bool _leaving(String now) {
    if (!_adds || _taken > 0) return false;
    if (now == ref.read(accountAdditionOriginProvider)) {
      _backTo = now;
      return true;
    }
    return now == _backTo &&
        ref.read(authNavigationStateProvider) != AuthNavigationState.needsLogin;
  }

  void _follow() {
    final now = ref.read(settledActiveAccountIdProvider);
    if (now == null || _leaving(now)) return;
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
  }

  @override
  Widget build(BuildContext context) {
    ref
      ..listen(settledActiveAccountIdProvider, (_, _) => _follow())
      ..listen(accountAdditionOriginProvider, (_, _) => _follow())
      ..listen(authNavigationStateProvider, (_, _) => _follow());
    final asOpened = _taken == 0;
    return AuthenticationPage(
      key: ValueKey(_taken),
      serverConfig: asOpened ? widget.serverConfig : null,
      backendConfig: asOpened ? widget.backendConfig : null,
      browserSignIn: asOpened ? widget.browserSignIn : null,
    );
  }
}
