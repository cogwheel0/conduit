part of 'channels_service.dart';

extension on ChannelsService {
  /// What [read] gives of channel [id]. Refused to this account, the channel is
  /// not found, as one that is gone.
  Future<T> _ofChannel<T>(String id, Future<T> Function() read) async {
    try {
      return await read();
    } on DioException catch (error) {
      if (!channelRefused(_container.read, error)) rethrow;
      _container.read(refusedChannelsProvider.notifier).readEnded(id, error);
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'the server refuses the channel',
      );
    }
  }

  /// The messages of a channel itself.
  Future<ChannelMessages> _ownMessages(
    Object session,
    ChannelMessagesQuery query,
  ) async {
    final channelId = query.channelId;
    _subscribe(channelId);
    final provider = channelMessagesProvider(channelId);
    _watch(channelId, null, provider, () {
      return _container.read(provider.notifier);
    });
    // Refused elsewhere, as in a thread: a read of its own tells.
    if (_container.read(channelRefusedProvider(channelId))) {
      _container.invalidate(provider);
    }
    final (messages, hasOlder) = await _ofChannel(
      channelId,
      () => _readList(
        session,
        channelId,
        _container.read(provider.notifier),
        provider,
        provider.future,
        older: query.older,
      ),
    );
    return ChannelMessages(
      channelId: channelId,
      messages: messages.map(_message).toList(growable: false),
      hasOlder: hasOlder,
    );
  }

  /// Once the server refuses channel [id], the windows that show it ask for it
  /// again and are told so, and the list is read without it.
  void _watchRefusal(String id) {
    if (_disposed) return;
    _refusals.putIfAbsent(
      id,
      () => _container.listen<bool>(channelRefusedProvider(id), (_, refused) {
        if (!refused) return;
        _events?.emit(
          ConduitEventSpecs.channelsMessage,
          ChannelMessagesChanged(channelId: id, full: true),
          scope: ChannelsService.scopeFor(id),
        );
        unawaited(
          _container.read(channelsListProvider.notifier).refresh(quiet: true),
        );
      }),
    );
  }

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
