part of 'channel_page.dart';

/// The thread sheet a page has open on a phone: its parent message, and the
/// sheet's context once it is built (to close it).
final _threadSheets = Expando<({String parentId, BuildContext? sheet})>();

/// The thread a tapped notification asks the page to open.
extension _ChannelThreadTarget on _ChannelPageState {
  /// Opens [ChannelPage.openThreadId] when this update brought a new target:
  /// another thread, another tap ([ChannelPage.openThreadTap]), or another
  /// channel. The router keeps a channel page up across those (its key is the
  /// route's path pattern), so they arrive here rather than in initState.
  /// A target taken away leaves a read still under way for it to open nothing.
  void _openNewThreadTarget(ChannelPage oldWidget) {
    final parentId = widget.openThreadId;
    if (parentId == null) {
      if (oldWidget.openThreadId != null) _threadTargetGeneration += 1;
      return;
    }
    if (parentId == oldWidget.openThreadId &&
        widget.openThreadTap == oldWidget.openThreadTap &&
        widget.channelId == oldWidget.channelId) {
      return;
    }
    unawaited(_openThreadOnArrival(parentId));
  }

  /// Opens [message]'s thread: a sheet on a phone, the side panel on a
  /// tablet. The newest choice wins: a thread read still under way for an
  /// earlier target opens nothing after this. A phone shows one sheet at
  /// most, as a tablet shows one panel: the same thread keeps its sheet, and
  /// another replaces it.
  void _openThread(ChannelMessage message) {
    _threadTargetGeneration += 1;
    if (usesPersistentTabletSidebar(context)) {
      ref.invalidate(threadMessagesProvider(widget.channelId, message.id));
      _showThreadParent(message);
      return;
    }
    final open = _threadSheets[this];
    if (open?.parentId == message.id) return;
    ref.invalidate(threadMessagesProvider(widget.channelId, message.id));
    if (open?.sheet case final sheet? when sheet.mounted) Navigator.pop(sheet);
    _threadSheets[this] = (parentId: message.id, sheet: null);
    unawaited(
      ThemedSheets.showCustom<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (ctx) {
          _threadSheets[this] = (parentId: message.id, sheet: ctx);
          return SizedBox(
            height: MediaQuery.of(ctx).size.height * 0.85,
            child: ThreadPanel(
              channelId: widget.channelId,
              parentMessage: message,
              onClose: () => Navigator.pop(ctx),
              onReactionTap: _toggleReaction,
              overflowButtonBuilder: (size) =>
                  _buildAttachmentButton(size, parentMessageId: message.id),
            ),
          );
        },
      ).whenComplete(() {
        if (_threadSheets[this]?.parentId == message.id) {
          _threadSheets[this] = null;
        }
      }),
    );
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
