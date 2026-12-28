part of 'channels_service.dart';

extension on ChannelsService {
  /// What the list [key] holds, and whether there is more. One that was read
  /// before answers with what is known at once. It is read again if a message
  /// may have been missed, and what changed is announced. Nothing is kept or
  /// asked for once [session] is over.
  Future<(List<ChannelMessage>, bool)> _readList(
    Object session,
    String key,
    LiveMessages list,
    AsyncValue<List<ChannelMessage>> known,
    ProviderListenable<Future<List<ChannelMessage>>> read, {
    required bool older,
  }) async {
    // One whose read failed is tried again meanwhile: nothing to wait for.
    final settled = !known.isLoading || known.retrying;
    final kept = settled && known.hasValue && list.holdsOwnMessages;
    if (older) {
      if (!settled) {
        // The page on its way would take the place of the older ones.
        try {
          await readSettled(_container, read);
        } on Object {
          // What was known goes on.
        }
        _sameAccount(session);
      }
      await list.loadMore();
      _sameAccount(session);
    }
    final reopened = kept && !older;
    final messages = reopened
        ? known.requireValue
        : await readSettled(_container, read);
    _sameAccount(session);
    final hasOlder = list.hasMore();
    _snapshots[key] = messages;
    // One just read may have been left meanwhile, and is heard again now.
    if (!older && (reopened ? list.mayHaveMissed : list.canCatchUp)) {
      list.readAgain();
    }
    return (messages, hasOlder);
  }
}
