part of 'channels_service.dart';

/// Messages the windows send. The window that sends one shows it itself until
/// it is answered, so nobody is told of the server's copy before that: the
/// socket can bring it first, and it would stand there twice.
extension _Sending on ChannelsService {
  Future<ChannelMessageDto> _send(
    String channelId, {
    required String content,
    required String? parentId,
    required String? replyToId,
    required List<Map<String, dynamic>> files,
  }) async {
    final session = _session();
    // Sent again after it failed, it is looked for on the server first.
    final unsent = _sends.unsent(
      channelId,
      content: content,
      parentId: parentId,
      replyToId: replyToId,
      files: files,
    );
    // One the windows don't hold can be gone: words that were kept answer it.
    final held = replyToId == null ? null : _held(channelId, replyToId);
    final replyTo = replyToId == null
        ? null
        : held ?? ChannelMessage(id: replyToId, channelId: channelId);
    final sending = unsent != null
        ? (id: unsent, sent: _sends.again(unsent))
        : _sends.send(
            channelId,
            content: content,
            parentId: parentId,
            replyTo: replyTo,
            replyToIsThere: replyTo == null || held != null
                ? null
                : _container
                      .read(channelDraftsProvider)
                      .stillThere(channelId, replyTo)
                      .then((message) => message != null),
            files: files,
          );
    _answering[sending.id] = null;
    try {
      final message = await sending.sent;
      _sameAccount(session);
      // A window can have had it from here, as one that wasn't sent.
      if (unsent != null) _unsentGone(channelId, parentId, unsent);
      return _message(_shown(message)!);
    } on Object catch (error) {
      final told = _refusalUnder(session) ?? tailscaleRefusalRpcError(error);
      throw RpcError(
        code: told?.code ?? failedOrNotReachedCode(error),
        // Found on the server later, it is told as gone under this id, and with the
        // next page it is not among the unsent: also once another account is in use.
        args: {...?told?.args, 'sendId': sending.id},
        debugMessage: 'not posted: ${error.runtimeType}',
      );
    } finally {
      // After the answer, which goes first over the same connection.
      Timer.run(() => _answered(channelId, parentId, sending.id));
    }
  }

  /// What wasn't sent in [channelId], or in its thread [parentId]: also what an
  /// earlier run left.
  List<ChannelUnsentDto> _unsent(String channelId, String? parentId) => [
    for (final send in _container.read(channelSendsProvider))
      if (send.failed &&
          send.channelId == channelId &&
          send.parentId == parentId)
        ChannelUnsentDto(
          message: _message(send.message),
          afterMs: ChannelsService._ms(send.there),
        ),
  ];

  /// Whether [message], new to a list, is one its window waits for.
  bool _waitsForAnswer(ChannelMessage message) {
    final id = _sends.sentAs(message.id);
    if (id == null || !_answering.containsKey(id)) return false;
    _answering[id] = message;
    return true;
  }

  void _answered(String channelId, String? parentId, String id) {
    final message = _answering.remove(id);
    if (_disposed || message == null) return;
    final now = _held(channelId, message.id);
    // Deleted meanwhile, or another account's by now.
    if (now == null) return;
    _events?.emit(
      ConduitEventSpecs.channelsMessage,
      ChannelMessagesChanged(
        channelId: channelId,
        parentId: parentId,
        upserts: [_message(_shown(now)!)],
      ),
      scope: ChannelsService.scopeFor(channelId),
    );
  }

  /// [send] was told as failed, and the server has it after all, or a window let go
  /// of it: each lets go of its own.
  void _foundLate(ChannelSend send) =>
      _unsentGone(send.channelId, send.parentId, send.id);

  void _unsentGone(String channelId, String? parentId, String id) =>
      _events?.emit(
        ConduitEventSpecs.channelsMessage,
        ChannelMessagesChanged(
          channelId: channelId,
          parentId: parentId,
          removed: [id],
        ),
        scope: ChannelsService.scopeFor(channelId),
      );
}
