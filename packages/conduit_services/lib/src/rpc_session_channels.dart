part of 'rpc_session.dart';

extension _ChannelHandlers on RpcSession {
  /// `channels.*`.
  void _registerChannels() {
    const ok = OkResult(ok: true);
    _on(ConduitMethodSpecs.channelsList, (_) => _requireChannels().list());
    _on(ConduitMethodSpecs.channelsSave, (e) => _requireChannels().save(e));
    _on(
      ConduitMethodSpecs.channelsDelete,
      (ref) => _requireChannels().delete(ref.id),
    );
    _on(
      ConduitMethodSpecs.channelsLeave,
      (ref) => _requireChannels().leave(ref.id),
    );
    _on(
      ConduitMethodSpecs.channelsMessages,
      (q) => _requireChannels().messages(q),
    );
    _on(ConduitMethodSpecs.channelsPost, (p) => _requireChannels().post(p));
    _on(ConduitMethodSpecs.channelsUnsent, (q) => _requireChannels().unsent(q));
    _on(ConduitMethodSpecs.channelsDropUnsent, (p) async {
      await _requireChannels().dropUnsent(p);
      return ok;
    });
    _on(
      ConduitMethodSpecs.channelsEditMessage,
      (e) => _requireChannels().editMessage(e),
    );
    _on(ConduitMethodSpecs.channelsDeleteMessage, (p) async {
      await _requireChannels().deleteMessage(p);
      return ok;
    });
    _on(ConduitMethodSpecs.channelsReact, (p) async {
      await _requireChannels().react(p);
      return ok;
    });
    _on(ConduitMethodSpecs.channelsPin, (p) async {
      await _requireChannels().pin(p);
      return ok;
    });
    _on(ConduitMethodSpecs.channelsTyping, (p) {
      _requireChannels().typing(p);
      return ok;
    });
    _on(ConduitMethodSpecs.channelsMarkRead, (ref) async {
      await _requireChannels().markRead(ref.id);
      return ok;
    });
    _on(
      ConduitMethodSpecs.channelsMembers,
      (ref) => _requireChannels().members(ref.id),
    );
    _on(
      ConduitMethodSpecs.channelsOpen,
      (ref) => _requireChannels().open(ref.id),
    );
    _on(
      ConduitMethodSpecs.channelsResolveLink,
      (link) => _requireChannels().resolveLink(link.url),
    );
    _on(ConduitMethodSpecs.channelsFocus, (p) async {
      await _requireChannels().focus(p.id, window: sessionId);
      return ok;
    });
    _on(ConduitMethodSpecs.channelsAnswering, (p) {
      _requireChannels().answering(p, window: sessionId);
      return ok;
    });
    _on(
      ConduitMethodSpecs.channelsSetMuted,
      (p) => _requireChannels().setMuted(p),
    );
    _on(
      ConduitMethodSpecs.channelsMentions,
      (q) => _requireChannels().mentions(q),
    );
    _on(
      ConduitMethodSpecs.channelsMemberPage,
      (q) => _requireChannels().memberPage(q),
    );
    _on(
      ConduitMethodSpecs.channelsAddMembers,
      (p) => _requireChannels().addMembers(p),
    );
    _on(
      ConduitMethodSpecs.channelsRemoveMember,
      (p) => _requireChannels().removeMember(p),
    );
    _on(
      ConduitMethodSpecs.channelsAppAction,
      (p) => _requireChannels().appAction(p),
    );
  }
}
