part of 'channels_service.dart';

/// What the user changes on a message, shown before the server has answered:
/// the core keeps it over its lists ([ChannelChanges]), and the windows are
/// told of the lists as they are shown.
extension _ChangesUnderWay on ChannelsService {
  List<ChannelMessage> _allShown(List<ChannelMessage> held) =>
      shownChannelMessages(
        held,
        _container.read(channelChangesProvider),
        _container.read(currentUserProvider2),
      );

  /// [message] as it is shown by itself, as a thread's first message is: until
  /// the server took its deletion, that thread still hangs off it.
  ChannelMessage? _shown(ChannelMessage? message) {
    if (message == null) return null;
    final change = _container.read(channelChangesProvider)[message.id];
    return change?.over(message, _container.read(currentUserProvider2)) ??
        message;
  }

  /// Message [id] as the server has it, or what is known of it: its id.
  ChannelMessage _held(String channelId, String id) {
    final key = '$channelId/$id';
    ChannelMessage? found = _onPage(channelId, id) ?? _roots[key];
    for (final watched in _watched.keys) {
      if (found != null) break;
      if (!watched.startsWith('$channelId/')) continue;
      final root = watched.substring(channelId.length + 1);
      final thread = threadMessagesProvider(channelId, root);
      if (_container.read(thread.exists) &&
          _container.read(thread.notifier).holdsOwnMessages) {
        found = _among(_container.read(thread).value, id);
      }
    }
    return found ?? ChannelMessage(id: id, channelId: channelId);
  }

  static ChannelMessage? _among(List<ChannelMessage>? messages, String id) =>
      messages?.firstWhereOrNull((message) => message.id == id);

  void _announceChanges(
    Map<String, ChannelChange>? before,
    Map<String, ChannelChange> now,
  ) {
    for (final tell in [..._again.values]) {
      tell();
    }
    for (final MapEntry(:key, value: root) in {..._roots}.entries) {
      if (identical(before?[root.id], now[root.id])) continue;
      _tellRoot(
        key.substring(0, key.length - root.id.length - 1),
        root.id,
        root,
      );
    }
  }
}
