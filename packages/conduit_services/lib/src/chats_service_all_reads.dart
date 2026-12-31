part of 'chats_service.dart';

/// A Mark All as Read that the server has not answered ([UnansweredAllReads]).
extension _AllReads on ChatsService {
  void _announceAllReads() => _container.listen<Object?>(
    unansweredAllReadsProvider,
    (_, _) => _announceChange(const ChatsChanged()),
  );

  bool _readMeanwhile(Conversation conversation) =>
      _container.read(unansweredAllReadsProvider.notifier).reads(conversation);
}
