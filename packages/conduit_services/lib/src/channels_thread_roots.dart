part of 'channels_service.dart';

/// The messages threads hang off, kept in [ChannelsService._roots]: in no list
/// when one is older than its channel's page.
extension _ThreadRoots on ChannelsService {
  /// The message the thread [parentId] hangs off: the one the channel's page
  /// shows, or, older than that page, as the server has it now.
  Future<ChannelMessageDto?> _threadRoot(
    String channelId,
    String parentId,
  ) async {
    final session = _session();
    var root = _onPage(channelId, parentId);
    try {
      root ??= await readThreadRoot(_api(), channelId, parentId);
    } on Object catch (error) {
      DebugLogger.warning(
        'thread-root-failed',
        scope: 'daemon/channels',
        data: {'error': error.runtimeType.toString()},
      );
    }
    _sameAccount(session);
    if (root == null) return null;
    _roots['$channelId/$parentId'] = root;
    return _message(root);
  }

  /// The message [id] when the channel's own list holds it.
  ChannelMessage? _onPage(String channelId, String id) =>
      _snapshots[channelId]?.firstWhereOrNull((message) => message.id == id);

  /// Applies [change] to the message the thread [id] hangs off, when that
  /// thread was read, and tells the windows; null when it is gone.
  void _changeRoot(
    String channelId,
    String id,
    ChannelMessage? Function(ChannelMessage root) change,
  ) {
    final key = '$channelId/$id';
    final root = _roots[key];
    if (root == null) return;
    final next = change(root);
    if (next == root) return;
    next == null ? _roots.remove(key) : _roots[key] = next;
    _events?.emit(
      ConduitEventSpecs.channelsMessage,
      ChannelMessagesChanged(
        channelId: channelId,
        parentId: id,
        upserts: [if (next != null) _message(next)],
        removed: [if (next == null) id],
      ),
      scope: ChannelsService.scopeFor(channelId),
    );
  }

  /// The socket's word on a message a thread hangs off. The core's lists take
  /// it for what they hold; this is for the one they need not.
  void _onRootEvent(Map<String, dynamic> event, Object? type, Object? data) {
    final channelId = event['channel_id'];
    final id = data is Map ? data['message_id'] ?? data['id'] : data;
    if (channelId is! String || id is! String) return;
    if (!_roots.containsKey('$channelId/$id')) return;
    switch (type) {
      case 'message:delete':
        _changeRoot(channelId, id, (_) => null);
      case 'message:update' ||
              'message:reply' ||
              'message:reaction:add' ||
              'message:reaction:remove'
          when _onPage(channelId, id) == null:
        _refresh(channelId, id).ignore();
    }
  }
}
