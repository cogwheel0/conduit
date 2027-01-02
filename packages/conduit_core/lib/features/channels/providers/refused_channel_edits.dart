import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;

/// What was changed in a channel's form; null is as it was.
typedef ChannelEdit = ({String? name, String? description, bool? isPrivate});

/// The edits of channels that the server refused, for the form to open with. Another
/// session has none of them.
final refusedChannelEditsProvider = Provider<RefusedChannelEdits>((ref) {
  ref.watch(openWebUiAuthSessionEpochProvider);
  return RefusedChannelEdits();
});

final class RefusedChannelEdits {
  final _refused = <String, ChannelEdit>{};
  final _latest = <String, Object>{};

  ChannelEdit? of(String channelId) => _refused[channelId];

  /// The form of [channelId] was cancelled, or is sent again.
  void forget(String channelId) => _refused.remove(channelId);

  /// [send]s [edit], and keeps it where that fails, unless the channel was edited
  /// again since.
  Future<void> send(
    String channelId,
    ChannelEdit edit,
    Future<void> Function() send,
  ) async {
    forget(channelId);
    final asked = _latest[channelId] = Object();
    try {
      await send();
    } catch (_) {
      if (identical(_latest[channelId], asked)) _refused[channelId] = edit;
      rethrow;
    } finally {
      if (identical(_latest[channelId], asked)) _latest.remove(channelId);
    }
  }
}
