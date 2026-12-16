part of 'channel_page.dart';

/// The thread a tapped notification asks the page to open.
extension _ChannelThreadTarget on _ChannelPageState {
  /// Opens [ChannelPage.openThreadId] when this update brought a new target:
  /// another thread, another tap ([ChannelPage.openThreadTap]), or another
  /// channel. The router keeps a channel page up across those (its key is the
  /// route's path pattern), so they arrive here rather than in initState.
  void _openNewThreadTarget(ChannelPage oldWidget) {
    final parentId = widget.openThreadId;
    if (parentId == null ||
        (parentId == oldWidget.openThreadId &&
            widget.openThreadTap == oldWidget.openThreadTap &&
            widget.channelId == oldWidget.channelId)) {
      return;
    }
    unawaited(_openThreadOnArrival(parentId));
  }

  /// Opens the thread under message [parentId], read from the server, as a
  /// tap on its "Thread" row would; nothing when it can't be read, or when
  /// the page moved to another channel, account or target meanwhile.
  Future<void> _openThreadOnArrival(String parentId) async {
    final generation = ++_threadTargetGeneration;
    final channelId = widget.channelId;
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    try {
      final json = await api.getChannelMessage(channelId, parentId);
      if (json == null ||
          generation != _threadTargetGeneration ||
          !_ownsChannelRequest(api, authSessionEpoch, channelId)) {
        return;
      }
      _openThread(ChannelMessage.fromJson(json));
    } catch (error) {
      DebugLogger.warning(
        'thread-open-failed',
        scope: 'channels/page',
        data: {'error': error.runtimeType.toString()},
      );
    }
  }
}
