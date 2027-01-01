part of 'channels_service.dart';

extension on ChannelsService {
  /// What [read] gives of channel [id], asked for in [session]. Refused to that
  /// account, the channel is not found, as one that is gone.
  Future<T> _ofChannel<T>(
    Object session,
    String id,
    Future<T> Function() read,
  ) async {
    try {
      return await read();
    } on DioException catch (error) {
      _sameAccount(session);
      if (!channelRefused(_container.read, error)) rethrow;
      _container.read(refusedChannelsProvider.notifier).readEnded(id, error);
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'the server refuses the channel',
      );
    }
  }

  /// What [read] gives, or that the server could not be reached, where it is that
  /// and not its answer. Tailscale's refusals say so themselves.
  Future<T> _reached<T>(Future<T> Function() read) async {
    try {
      return await read();
    } on RpcError {
      rethrow;
    } on Object catch (error) {
      if (tailscaleRefusalRpcError(error) != null ||
          !channelUnreachable(
            error,
            online: _container.read(isOnlineProvider),
          )) {
        rethrow;
      }
      throw const RpcError(
        code: ConduitErrorCodes.connectionFailed,
        debugMessage: 'the server gave no answer for the channel',
      );
    }
  }

  /// The details of channel [id]. They end a refusal, as its messages do.
  Future<Channel> _ownDetails(Object session, ApiService api, String id) async {
    final channel = Channel.fromJson(
      await _ofChannel(session, id, () => api.getChannel(id)),
    );
    _sameAccount(session);
    _container.read(refusedChannelsProvider.notifier).readEnded(id);
    return channel;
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
    // Refused elsewhere, as its details: a read of its own tells.
    if (_container.read(channelRefusedProvider(channelId))) {
      _container.invalidate(provider);
    }
    final (messages, hasOlder) = await _ofChannel(
      session,
      channelId,
      () => _readList(
        session,
        channelId,
        _container.read(provider.notifier),
        provider,
        older: query.older,
      ),
    );
    return ChannelMessages(
      channelId: channelId,
      messages: messages.map(_message).toList(growable: false),
      hasOlder: hasOlder,
      unsent: query.older ? const [] : _unsent(channelId, null),
    );
  }

  /// Once the server refuses channel [id], the windows that show it ask for it
  /// again and are told so. The list is read without it, and with it again when
  /// that ends. Of a refused thread the channel itself is asked once: where it can
  /// be read, that is the thread's alone.
  void _watchRefusal(String id) {
    if (_disposed) return;
    Object? refusedIn;
    _refusals.putIfAbsent(
      id,
      () => _container.listen(_refusalOf(id), (before, refusal) {
        if (refusal == _Refusal.thread) {
          unawaited(_askAfterThread(id));
          return;
        }
        final refused = refusal == _Refusal.channel;
        if (refused == (before == _Refusal.channel)) return;
        // Another account's list is read anyway.
        if (!refused && !identical(refusedIn, _session())) return;
        refusedIn = _session();
        if (refused) {
          _events?.emit(
            ConduitEventSpecs.channelsMessage,
            ChannelMessagesChanged(channelId: id, full: true),
            scope: ChannelsService.scopeFor(id),
          );
        }
        unawaited(
          _container.read(channelsListProvider.notifier).refresh(quiet: true),
        );
      }),
    );
  }

  Future<void> _askAfterThread(String id) async {
    try {
      await _ownDetails(_session(), _api(), id);
    } on Object catch (error) {
      // Refused, that is noted. Otherwise the next read of it tells.
      DebugLogger.warning(
        'refused-thread-channel-not-read',
        scope: 'daemon/channels',
        data: {'error': error.runtimeType.toString()},
      );
    }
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
    ProviderBase<AsyncValue<List<ChannelMessage>>> provider, {
    required bool older,
    Future<void> Function()? beside,
  }) async {
    // Once: one asked for again already is on its way, its failure still there.
    final before = _container.read(provider);
    if (refusesChannel(before.error) &&
        (!before.isLoading || before.retrying)) {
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
    // Asked for again, it is not waited for until its next try.
    if (!older && !kept && settled) forgetFailure(_container, provider);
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
        : await readFirstAnswer(_container, provider);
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
    messages = _allShown(messages);
    _snapshots[key] = messages;
    _pages[key] = list.pagesRead;
    // One just read may have been left meanwhile, and is heard again now.
    if (!older && (reopened ? list.mayHaveMissed : list.canCatchUp)) {
      list.readAgain();
    }
    return (messages, hasOlder);
  }
}

/// What of a channel the server refuses the account.
enum _Refusal { nothing, thread, channel }

final _refusalOf = Provider.autoDispose.family<_Refusal, String>((ref, id) {
  if (!ref.watch(channelRefusedProvider(id))) return _Refusal.nothing;
  return ref.watch(refusedChannelsProvider)[id]?.threadOnly ?? true
      ? _Refusal.thread
      : _Refusal.channel;
});
