part of 'channel_page.dart';

/// The thread sheet a page has open on a phone, from the moment it is asked
/// for: its channel and parent message, and the sheet's context once it is
/// built (to close it).
final _threadSheets = Expando<_ThreadSheet>();

class _ThreadSheet {
  _ThreadSheet(this.channelId, this.parentId);

  final String channelId;
  final String parentId;
  BuildContext? sheet;
}

/// The thread a tapped notification asks the page to open.
extension _ChannelThreadTarget on _ChannelPageState {
  /// Reads again what this page did not get: the channel's details, its
  /// messages unless they were [read], and the thread it is to open.
  void _readAgain({required bool read}) {
    if (!_details.isRead) {
      unawaited(_loadChannel());
    } else if (!read) {
      // Alone: reading the details counts the channel as read.
      ref.invalidate(channelMessagesProvider(widget.channelId));
    }
    if (_threadTarget case final parentId?) {
      unawaited(_openThreadOnArrival(parentId));
    }
  }

  /// Opens [ChannelPage.openThreadId] when this update brought a new target:
  /// another thread, another tap ([ChannelPage.openThreadTap]), or another
  /// channel. The router keeps a channel page up across those (its key is the
  /// route's path pattern), so they arrive here rather than in initState.
  /// A target taken away leaves a read still under way for it to open nothing.
  void _openNewThreadTarget(ChannelPage oldWidget) {
    final parentId = widget.openThreadId;
    if (parentId == null) {
      if (oldWidget.openThreadId != null) {
        _threadTargetGeneration += 1;
        _threadTarget = null;
      }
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
    _threadTarget = null;
    if (usesPersistentTabletSidebar(context)) {
      ref.invalidate(threadMessagesProvider(widget.channelId, message.id));
      _showThreadParent(message);
      return;
    }
    final open = _threadSheets[this];
    if (open?.parentId == message.id) return;
    ref.invalidate(threadMessagesProvider(widget.channelId, message.id));
    if (open?.sheet case final sheet? when sheet.mounted) {
      _closeThreadSheet(sheet);
    }
    final presented = _threadSheets[this] = _ThreadSheet(
      widget.channelId,
      message.id,
    );
    unawaited(
      ThemedSheets.showCustom<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (ctx) {
          // Replaced before it was first built: it can't be closed until now.
          // Nor is a parent message shown under another channel.
          if ((presented.sheet == null &&
                  !identical(_threadSheets[this], presented)) ||
              presented.channelId != widget.channelId) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              final route = ModalRoute.of(ctx);
              if (route != null && route.isActive) {
                route.navigator?.removeRoute(route);
              }
            });
            return const SizedBox.shrink();
          }
          presented.sheet = ctx;
          // Up to the status bar: the channel's bar is hidden under a sheet, and
          // the thread's heading takes its place.
          return SizedBox.expand(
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
        if (identical(_threadSheets[this], presented)) {
          _threadSheets[this] = null;
        }
      }),
    );
  }

  /// Leaving a channel or its owner: a thread read under way opens nothing,
  /// and a thread sheet open or asked for closes.
  void _forgetThreadTargets() {
    _threadTargetGeneration += 1;
    _threadTarget = null;
    _dropThreadSheet();
  }

  /// Forgets the thread sheet open or asked for, and closes it once this
  /// frame is built; one not built yet closes itself when it is.
  void _dropThreadSheet() {
    final open = _threadSheets[this];
    if (open == null) return;
    _threadSheets[this] = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (open.sheet case final sheet? when sheet.mounted) {
        _closeThreadSheet(sheet);
      }
    });
  }

  /// Closes the thread sheet built at [sheet], with anything opened over it
  /// on its navigator, such as the reaction picker: left open, that would
  /// sit under the sheet that replaces it.
  void _closeThreadSheet(BuildContext sheet) {
    final route = ModalRoute.of(sheet);
    final navigator = route?.navigator;
    if (route == null || navigator == null || !route.isActive) return;
    navigator
      ..popUntil((top) => top == route)
      ..pop();
  }

  /// Opens the thread under message [parentId], read from the server, as a
  /// tap on its "Thread" row would, or says that it is gone or not open to
  /// the account; nothing when the server can't say, or when the page moved to
  /// another channel, account or target meanwhile.
  Future<void> _openThreadOnArrival(String parentId) async {
    final generation = ++_threadTargetGeneration;
    _threadTarget = parentId;
    final channelId = widget.channelId;
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    bool wanted() =>
        generation == _threadTargetGeneration &&
        _ownsChannelRequest(api, authSessionEpoch, channelId);
    try {
      final root = await readThreadRoot(api, channelId, parentId);
      if (!wanted()) return;
      if (root != null) return _openThread(root);
    } catch (error) {
      DebugLogger.warning(
        'thread-open-failed',
        scope: 'channels/page',
        data: {'error': error.runtimeType.toString()},
      );
      // Any other one is read again once the connection is back.
      if (!wanted() || !channelRefused(ref.read, error)) return;
    }
    // The thread alone, or the whole channel? The page says the latter.
    Object? refusal;
    try {
      await api.getChannel(channelId);
    } catch (error) {
      refusal = error;
    }
    if (!mounted || !wanted()) return;
    ref.read(refusedChannelsProvider.notifier).readEnded(channelId, refusal);
    // A server that can't say is asked again once the connection is back.
    if (refusal != null && !channelRefused(ref.read, refusal)) return;
    _threadTarget = null;
    // Left for a page over this one, or another tab.
    if (refusal != null || !TickerMode.valuesOf(context).enabled) return;
    _dropThreadSheet();
    AdaptiveSnackBar.show(
      context,
      message: AppLocalizations.of(context)!.channelLinkUnavailable,
      type: AdaptiveSnackBarType.error,
    );
  }
}
