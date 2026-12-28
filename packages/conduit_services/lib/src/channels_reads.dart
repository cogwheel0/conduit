part of 'channels_service.dart';

extension on ChannelsService {
  /// What the list [key] holds, and whether there is more. One that was read
  /// before answers with what is known at once. It is read again if a message
  /// may have been missed, and what changed is announced: after this answer,
  /// which waits for what goes [beside] it, or it would bring back the messages
  /// before. A list the server refuses since is asked for again. Nothing is
  /// kept or asked for once [session] is over.
  Future<(List<ChannelMessage>, bool)> _readList(
    Object session,
    String key,
    LiveMessages list,
    ProviderBase<AsyncValue<List<ChannelMessage>>> provider,
    ProviderListenable<Future<List<ChannelMessage>>> read, {
    required bool older,
    Future<void> Function()? beside,
  }) async {
    if (refusesChannel(_container.read(provider).error)) {
      _container.invalidate(provider);
    }
    final known = _container.read(provider);
    // One whose read failed is tried again meanwhile: nothing to wait for.
    final settled = !known.isLoading || known.retrying;
    final kept =
        settled &&
        known.hasValue &&
        list.holdsOwnMessages &&
        !refusesChannel(known.error);
    if (older) {
      if (!settled) {
        // The page on its way would take the place of the older ones. Once it
        // has failed, what was known goes on: the tries that follow take long.
        try {
          await readFirstAnswer(_container, provider);
        } on Object catch (error) {
          if (refusesChannel(error)) rethrow;
        }
        _sameAccount(session);
      }
      await list.loadMore();
      _sameAccount(session);
    }
    final reopened = kept && !older;
    final holds = _container.read(provider).hasValue && list.holdsOwnMessages;
    var messages = reopened || older && holds
        ? _container.read(provider).requireValue
        : await readSettled(_container, read);
    _sameAccount(session);
    if (beside != null) {
      await beside();
      _sameAccount(session);
      // With what came meanwhile.
      if (list.holdsOwnMessages) {
        messages = _container.read(provider).value ?? messages;
      }
    }
    final hasOlder = list.hasMore();
    _snapshots[key] = messages;
    _pages[key] = list.pagesRead;
    // One just read may have been left meanwhile, and is heard again now.
    if (!older && (reopened ? list.mayHaveMissed : list.canCatchUp)) {
      list.readAgain();
    }
    return (messages, hasOlder);
  }
}
