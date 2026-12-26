import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider, settledActiveAccountIdProvider;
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

  /// Whether no account was in use as the route opened, as while LibreChat has
  /// the chats, and not only that it wasn't read yet.
  late final bool _noneInUse;

  @override
  void initState() {
    super.initState();
    _adds = widget.serverConfig != null;
    _inUse = ref.read(settledActiveAccountIdProvider);
    final server = ref.read(activeServerProvider);
    _noneInUse = !server.isLoading && server.hasValue && server.value == null;
    _account = widget.serverConfig?.id ?? _inUse;
  }

  /// Whether the account in use has no session to go on with.
  bool get _mustSignIn => switch (ref.read(authNavigationStateProvider)) {
    AuthNavigationState.needsLogin => true,
    AuthNavigationState.error =>
      !(ref.read(authStateManagerProvider).value?.hasValidToken ?? false),
    AuthNavigationState.loading || AuthNavigationState.authenticated => false,
  };

  void _follow() {
    final now = ref.read(settledActiveAccountIdProvider);
    if (now == null) return;
    // Read for the first time, it is no other account; and a server added
    // becomes the account in use with its first sign-in.
    final another =
        (_inUse != null || _adds && _noneInUse) &&
        now != _inUse &&
        now != _account;
    // Leaving an addition takes the account before it into use, on the way to
    // the chat. The page signs in to the added server alone, whoever is in use.
    if (another && _adds && _taken == 0 && !_mustSignIn) return;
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
