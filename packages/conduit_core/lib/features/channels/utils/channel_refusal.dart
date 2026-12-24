import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show answeredWithWebPage;
import 'package:dio/dio.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;

/// Whether [error] is the server's own no to a read of a channel or a message
/// in it: gone, or not open to this account.
///
/// 400: the message is another channel's. 401: no permission for channels,
/// or a token refused ([channelRefused] tells them apart). A web page is a
/// proxy's in front of the server, which was not asked.
bool refusesChannel(Object? error) {
  final response = error is DioException ? error.response : null;
  return response != null &&
      const {400, 401, 403, 404}.contains(response.statusCode) &&
      !answeredWithWebPage(response.headers);
}

/// Whether [error] says that the account signed in now may not read the
/// channel or the message, or that it is gone: [refusesChannel], read with
/// [read] against the account's own state. Open WebUI words a 401 for an
/// account without channels as one for a token that ran out, so only the
/// account's permissions tell the two apart.
bool channelRefused(T Function<T>(ProviderListenable<T>) read, Object? error) {
  if (!refusesChannel(error) || !read(isAuthenticatedProvider2)) return false;
  if ((error as DioException).response?.statusCode != 401) return true;
  final features = read(userPermissionsProvider).value?['features'];
  return features is Map && features['channels'] == false;
}
