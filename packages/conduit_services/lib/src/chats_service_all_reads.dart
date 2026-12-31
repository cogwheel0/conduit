part of 'chats_service.dart';

/// Mark All as Read: whether it is offered, and one that the server has not
/// answered ([UnansweredAllReads]).
extension _AllReads on ChatsService {
  void _announceAllReads() => _container.listen<Object?>(
    unansweredAllReadsProvider,
    (_, _) => _announceChange(const ChatsChanged()),
  );

  bool _readMeanwhile(Conversation conversation) =>
      _container.read(unansweredAllReadsProvider.notifier).reads(conversation);

  /// The core's own answer; a container that cannot say offers nothing.
  bool _markAllReadOffered() {
    try {
      return markAllConversationsReadOffered(_container);
    } on Object {
      return false;
    }
  }
}
