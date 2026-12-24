import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/providers/app_providers.dart';

/// Whether this host says where the user is that a proxy asks for its sign-in
/// ([proxySignInNeededProvider]). One that does not shows the connection issue
/// in place of the app, as for a session the server refuses.
final proxySignInShownInPlaceProvider = Provider<bool>((ref) => false);

/// The account in use while a proxy in front of its server asks for its
/// sign-in, by the last answer that told; null otherwise. The account stays
/// signed in: what it stored here can be read, and nothing reaches its server.
final proxySignInNeededProvider = NotifierProvider<ProxySignInNeeded, String?>(
  ProxySignInNeeded.new,
);

final class ProxySignInNeeded extends Notifier<String?> {
  String? _account;

  /// Nobody has answered another account yet, nor one signed in to anew.
  @override
  String? build() {
    final signedIn = ref.watch(
      apiAuthTokenMirrorProvider.select((token) => token?.isNotEmpty ?? false),
    );
    final account = ref.watch(
      activeServerProvider.select((server) => server.value?.id),
    );
    _account = signedIn ? account : null;
    return null;
  }

  /// [accountId]'s server was asked, and the answer came from the proxy, or
  /// from the server itself. That of an account no longer in use says nothing.
  void answered(String accountId, {required bool byProxy}) {
    if (accountId != _account) return;
    state = byProxy ? accountId : null;
  }
}
