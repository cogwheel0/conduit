part of 'channels_service.dart';

typedef _Answer = ({
  String channelId,
  String? account,
  ProviderSubscription<bool> watch,
});

/// Whether the message that a window's next one answers is gone: the core's
/// [channelAnswerGoneProvider], as on the phones.
extension ChannelAnswers on ChannelsService {
  /// What [window]'s next message in [answering]'s channel answers, or nothing.
  void answering(ChannelAnswering answering, {required String window}) {
    final ChannelAnswering(:channelId, :messageId) = answering;
    final before = _answers[window];
    // A channel that closes says nothing of the one that is shown by now.
    if (messageId == null && before?.channelId != channelId) return;
    _answers.remove(window)?.watch.close();
    if (messageId == null || _disposed) return;
    final watch = _container.listen<bool>(
      channelAnswerGoneProvider((channelId: channelId, messageId: messageId)),
      (_, gone) => _tellGone(channelId, messageId, gone: gone),
    );
    _answers[window] = (
      channelId: channelId,
      account: _container.read(settledActiveAccountIdProvider),
      watch: watch,
    );
    if (watch.read()) _tellGone(channelId, messageId, gone: true);
  }

  /// With another account in use, [but] those in it: its server knows nothing of the
  /// others.
  void _forgetAnswers({String? but}) {
    _answers.removeWhere((_, answer) {
      if (but != null && answer.account == but) return false;
      answer.watch.close();
      return true;
    });
  }

  void _sentAlone(ChannelSend send, String replyToId) =>
      _tellGone(send.channelId, replyToId, gone: true);

  void _tellGone(String channelId, String messageId, {required bool gone}) =>
      _events?.emit(
        ConduitEventSpecs.channelsAnswerGone,
        ChannelAnswerChanged(
          channelId: channelId,
          messageId: messageId,
          gone: gone,
        ),
        scope: ChannelsService.scopeFor(channelId),
      );
}
