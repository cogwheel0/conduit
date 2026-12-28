import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show answeredWithWebPage;
import 'package:dio/dio.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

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
  return (error as DioException).response?.statusCode != 401 ||
      read(_channelsDeniedProvider);
}

/// Whether the account signed in now may not use channels at all, by its
/// permissions as last read in this session: what they said counts while they
/// are read again, and nothing that another session's said does.
final _channelsDeniedProvider = NotifierProvider<_ChannelsDenied, bool>(
  _ChannelsDenied.new,
);

class _ChannelsDenied extends Notifier<bool> {
  Object? _session;
  bool _denied = false;

  @override
  bool build() {
    final session = ref.watch(openWebUiAuthSessionEpochProvider);
    final answer = settledServerAnswer(ref.watch(userPermissionsProvider));
    // Without features it is the stand-in for a client not there yet.
    if (answer?['features'] case final Map<dynamic, dynamic> features) {
      _denied = features['channels'] == false;
      _session = session;
    }
    return _denied && identical(_session, session);
  }
}

/// The server's last no to a read of each channel in this session, by the
/// channel's id: its details, its messages or a thread's. One that goes through
/// takes it back, and nothing else does, such as a read that times out later. A
/// thread's says nothing against the channel's own.
///
/// Kept as the error: a 401 counts once the permissions are there to tell
/// ([channelRefusedProvider]).
final refusedChannelsProvider =
    NotifierProvider<RefusedChannels, Map<String, ChannelRefusal>>(
      RefusedChannels.new,
    );

/// The server's no, and whether only a thread of the channel had it.
typedef ChannelRefusal = ({Object error, bool threadOnly});

class RefusedChannels extends Notifier<Map<String, ChannelRefusal>> {
  @override
  Map<String, ChannelRefusal> build() {
    ref.watch(openWebUiAuthSessionEpochProvider);
    return const {};
  }

  /// A read of channel [channelId], or of a [thread] in it, ended, with [error]
  /// or through.
  void readEnded(String channelId, [Object? error, bool thread = false]) {
    final known = state[channelId];
    if (thread && known?.threadOnly == false) return;
    if (error != null) {
      if (!refusesChannel(error)) return;
      // A 401 may be the sign-in's, which takes no clearer no back.
      final ranOut = (error as DioException).response?.statusCode == 401;
      if (ranOut && known != null) return;
      state = {...state, channelId: (error: error, threadOnly: thread)};
    } else if (known != null) {
      state = {...state}..remove(channelId);
    }
  }
}

/// Whether the server refuses the account channel [channelId]: nothing of it is
/// shown then, whatever is still held.
final channelRefusedProvider = Provider.autoDispose.family<bool, String>(
  (ref, channelId) => channelRefused(
    ref.watch,
    ref.watch(refusedChannelsProvider)[channelId]?.error,
  ),
);

/// Whether [error] is a server that could not be reached, and not its answer.
bool channelUnreachable(Object? error, {required bool online}) =>
    !online ||
    error is TimeoutException ||
    error is DioException && error.response == null;
