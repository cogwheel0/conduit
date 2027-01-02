import 'dart:async';
import 'dart:math' show max;

import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/held_for_account.dart';
import 'package:conduit_core/providers/unanswered_changes.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_actions.dart'
    show editChannel;
import 'package:conduit_core/features/channels/utils/channel_refusal.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show OpenWebUiAccountChangedException;

import 'channel_sends.dart';
import 'channel_socket_handler.dart';
import 'channel_drafts.dart';
import 'refused_channel_edits.dart';

part 'channel_providers.g.dart';

/// How far each channel is read this session, by the server's clock
/// (`created_at`, nanoseconds): the time of the newest message shown, or of
/// the last one the list knew when the user marked it read. It only grows.
@Riverpod(keepAlive: true)
Map<String, int> newestShownInChannels(Ref ref) {
  ref.watch(openWebUiAuthSessionEpochProvider);
  return <String, int>{};
}

/// Moves how far [channelId] is read in [newestShown] up to [at]; whether that
/// was further than before.
bool raiseNewestShown(Map<String, int> newestShown, String channelId, int at) {
  if (at <= (newestShown[channelId] ?? 0)) return false;
  newestShown[channelId] = at;
  return true;
}

/// Tells the server that [channelId] is read now: it stamps the read as it
/// comes in, and takes it only once the connection is in the channel's room
/// (socket/main.py, channel_events). Without a connection nothing is sent.
/// The socket would send it on connecting, and whatever was posted meanwhile
/// would count as read; [ChannelsList] tells such a read when it can.
void sendChannelRead(SocketService? socket, String channelId) {
  if (socket == null || !socket.isConnected) return;
  socket.emit('events:channel', {
    'channel_id': channelId,
    'data': {'type': 'last_read_at'},
  });
}

typedef _ListAccount = (ApiService?, String?, Object);

/// A read of the channel list that was asked for, by one or by several.
final class _AskedList {
  _AskedList(this.account, {required this.byBuild, required this.showsFailure});

  final _ListAccount account;

  /// Whether the provider's own build waits for it, and so publishes it.
  final bool byBuild;

  /// Whether a failure is to be shown: somebody asked for the list, or none
  /// was there.
  bool showsFailure;

  /// How often it was requested; only the latest request answers.
  int requests = 0;

  /// The list was changed here since the latest request, whose answer may not
  /// have the change.
  bool outdated = false;

  /// What everyone who asked waits for; null when it was dropped, for another
  /// account's or with the provider.
  final answer = Completer<AsyncValue<List<Channel>>?>();
}

/// Fetches and manages the list of all channels.
@Riverpod(keepAlive: true)
class ChannelsList extends _$ChannelsList with HeldForAccount<List<Channel>> {
  /// The list being read, until it is answered.
  _AskedList? _asked;

  /// This account's: the list, and the changes to it on their way.
  var _changes = UnansweredChanges<List<Channel>>();
  ListAccount? _changesOf;

  /// Whether a channel is muted, while a change of that is on its way: for one
  /// without a row.
  final _openMutes = <String, UnansweredChanges<bool>>{};

  /// The same for its name, its description and whether it is private.
  final _openEdits = <String, UnansweredChanges<Channel>>{};

  @override
  Future<List<Channel>> build() async {
    startForAccount();
    final whose = ref.read(listAccountProvider);
    if (!identical(whose, _changesOf)) {
      _changes = UnansweredChanges();
      _changesOf = whose;
      _openMutes.clear();
      _openEdits.clear();
    }
    final api = ref.watch(apiServiceProvider);
    ref.watch(openWebUiSessionKeyProvider);
    ref.watch(openWebUiAuthSessionEpochProvider);
    ref.onDispose(_dropAsked);
    if (api == null) return [];
    final asked = _asked = _AskedList(
      _account(),
      byBuild: true,
      showsFailure: true,
    );
    unawaited(_request(api, asked));
    final answer = await asked.answer.future;
    // Dropped: another build or a state set since stands in its place.
    if (answer == null) return state.value ?? const <Channel>[];
    // `requireValue` wraps a failure, and the retry rules go by what it is.
    if (answer case AsyncError(:final error, :final stackTrace)) {
      Error.throwWithStackTrace(error, stackTrace);
    }
    return answer.requireValue;
  }

  /// Whose list it is: the server, the sign-in and its session.
  _ListAccount _account() => (
    ref.read(apiServiceProvider),
    ref.read(openWebUiSessionKeyProvider),
    ref.read(openWebUiAuthSessionEpochProvider),
  );

  void _dropAsked() {
    _asked?.answer.complete(null);
    _asked = null;
  }

  /// Requests the list for [asked]. The latest request answers, unless the
  /// list was changed here meanwhile: then it is requested again.
  Future<void> _request(ApiService api, _AskedList asked) async {
    final request = ++asked.requests;
    asked.outdated = false;
    final result = await AsyncValue.guard(() async {
      final (rows, enabled) = await api.getChannels();
      return (rows.map(Channel.fromJson).toList(), enabled);
    });
    if (!identical(asked, _asked) || request != asked.requests) return;
    if (_account() != asked.account) return _dropAsked();
    if (asked.outdated) {
      // Not waited for: a busy channel can outdate each answer in turn.
      unawaited(_request(api, asked));
      return;
    }
    _asked = null;
    final answer = result.whenData((read) {
      final (channels, enabled) = read;
      ref.read(channelsFeatureEnabledProvider.notifier).setEnabled(enabled);
      _changes.read(
        channels.map(_readWhereShown).toList()
          ..sort((a, b) => (b.updatedAt ?? 0).compareTo(a.updatedAt ?? 0)),
      );
      return _changes.shown!;
    });
    // Here, not where it is awaited: the account may be another one by then.
    if (!asked.byBuild && (!answer.hasError || asked.showsFailure)) {
      state = answer;
    }
    asked.answer.complete(answer);
  }

  /// [row] without its unread count when everything in the channel has been
  /// shown here, which the server is then told again: the read was made
  /// before the connection could take it. A newer message leaves the row as it
  /// is, a thread's reply too, since `last_message_at` counts those.
  Channel _readWhereShown(Channel row) {
    final newest = row.lastMessageAt;
    final shown = ref.read(newestShownInChannelsProvider)[row.id];
    if (row.unreadCount == 0 ||
        newest == null ||
        shown == null ||
        newest > shown) {
      return row;
    }
    sendChannelRead(ref.read(socketServiceProvider), row.id);
    return row.copyWith(unreadCount: 0);
  }

  /// The connection has joined its channels' rooms, or signed in again in
  /// them: it brings every message, and the server takes reads. So messages
  /// read before that are read again, as some may be missing, and the list,
  /// to tell the server the reads it has not taken.
  void onRoomsJoined() {
    ref.read(channelRoomsJoinedProvider.notifier).joined();
    if (ref.read(newestShownInChannelsProvider).isEmpty) return;
    unawaited(refresh(quiet: true));
  }

  /// Reads the list again. A [quiet] read, one nobody asked for, leaves the
  /// list that is there when it fails, unless it joins one that was asked
  /// for. Ends as its own request is answered, though a change made here
  /// meanwhile has the list requested once more.
  Future<void> refresh({bool quiet = false}) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      _dropAsked();
      state = const AsyncValue.data(<Channel>[]);
      return;
    }
    final account = _account();
    final showsFailure = !quiet || state.value == null;
    if (_asked case final asked? when asked.account == account) {
      asked.showsFailure |= showsFailure;
      return _request(api, asked);
    }
    _dropAsked();
    final asked = _asked = _AskedList(
      account,
      byBuild: false,
      showsFailure: showsFailure,
    );
    // The list there stays while it is read again, for changes to it.
    if (state.value == null) state = const AsyncValue.loading();
    await _request(api, asked);
  }

  /// The list as the server has it, without the changes on their way.
  List<Channel> get _said => _changes.said ?? state.value ?? const [];

  void _say(List<Channel> said) {
    _changes.read(said);
    _show();
  }

  void _show() {
    // A read asked for before this may not have it.
    _asked?.outdated = true;
    if (_changes.shown case final shown?) state = AsyncValue.data(shown);
    if (ref.read(activeChannelProvider) case final open?) {
      _showMuteOf(open.id);
      _showEditOf(open.id);
    }
  }

  /// Lays [over] the list at once, and takes it back when [send] is refused,
  /// which this then throws. Nothing is sent for another account than the one
  /// it was asked for.
  Future<R> _change<R>({
    required List<Channel> Function(List<Channel> shown) over,
    required Future<R> Function(ApiService api) send,
    required List<Channel> Function(List<Channel> said, R answer) taken,
  }) {
    final changes = _changes;
    final isTheirs = stillHeldForNow();
    if (state.value case final there? when changes.said == null) {
      changes.read(there);
    }
    return changes.change(
      over: over,
      send: () {
        final api = isTheirs() ? ref.read(apiServiceProvider) : null;
        if (api == null) throw const OpenWebUiAccountChangedException();
        return send(api);
      },
      taken: (said, answer) => said == null ? null : taken(said, answer),
      shows: () {
        if (isTheirs() && identical(changes, _changes)) _show();
      },
    );
  }

  /// Leaves [channelId], which is gone from the list and closed at once, and
  /// back in the list when the server refuses: this then throws.
  Future<void> leave(String channelId) => _withItsWords(
    channelId,
    _part(
      channelId,
      (api) => api.updateMemberActiveStatus(channelId, isActive: false),
    ),
  );

  /// Once the channel is gone ([parted]), what is written in it goes, too.
  Future<void> _withItsWords(String channelId, Future<void> parted) async {
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    await parted;
    if (ref.mounted &&
        identical(ref.read(openWebUiAuthSessionEpochProvider), session)) {
      unawaited(ref.read(channelDraftsProvider).channelGone(channelId));
    }
  }

  /// Deletes [channelId] for everybody, shown as in [leave].
  Future<void> delete(String channelId) => _withItsWords(
    channelId,
    _part(channelId, (api) => api.deleteChannel(channelId)),
  );

  Future<void> _part(
    String channelId,
    Future<void> Function(ApiService api) send,
  ) {
    List<Channel> others(List<Channel> channels) => [
      for (final channel in channels)
        if (channel.id != channelId) channel,
    ];
    if (ref.read(activeChannelProvider)?.id == channelId) {
      ref.read(activeChannelProvider.notifier).clear();
    }
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    return _change<void>(
      over: others,
      send: (api) async {
        await send(api);
        if (ref.mounted &&
            identical(ref.read(openWebUiAuthSessionEpochProvider), session)) {
          await ref.read(channelSendsProvider.notifier).forget(channelId);
        }
      },
      taken: (said, _) => others(said),
    );
  }

  void addChannel(Channel channel) =>
      _say([channel, ..._said.where((item) => item.id != channel.id)]);

  void removeChannel(String channelId) {
    final current = _said;
    if (!current.any((channel) => channel.id == channelId)) return;
    _say(current.where((c) => c.id != channelId).toList());
  }

  void updateChannel(Channel updated) {
    final current = _said;
    final index = current.indexWhere((channel) => channel.id == updated.id);
    if (index < 0 || current[index] == updated) return;
    _say(List<Channel>.of(current)..[index] = updated);
  }

  /// Edits [channel], which is as its form was filled in ([editChannel]): it
  /// shows at once in the list and as the open channel, then as the server
  /// stored it, and without this again when the server refuses. This then
  /// throws, and the edit is kept for the form ([refusedChannelEditsProvider]).
  /// Nothing is sent where nothing was changed.
  Future<void> edit(
    Channel channel, {
    required String name,
    required String description,
    bool? isPrivate,
  }) async {
    final id = channel.id;
    final renamed = name != channel.name.trim();
    final described = description != channel.description.trim();
    final moved = isPrivate != null && isPrivate != channel.isPrivate;
    final refused = ref.read(refusedChannelEditsProvider);
    if (!renamed && !described && !moved) return refused.forget(id);
    Channel edited(Channel now) => now.copyWith(
      name: renamed ? name : now.name,
      description: described ? description : now.description,
      isPrivate: moved ? isPrivate : now.isPrivate,
    );
    List<Channel> inRow(
      List<Channel> channels,
      Channel Function(Channel row) change,
    ) => [for (final row in channels) row.id == id ? change(row) : row];

    final isTheirs = stillHeldForNow();
    final open = _openEdits[id] ??= UnansweredChanges(inTurn: false);
    if (open.said == null) {
      final active = ref.read(activeChannelProvider);
      open.read(active?.id == id ? active! : channel);
    }
    final edit = (
      name: renamed ? name : null,
      description: described ? description : null,
      isPrivate: moved ? isPrivate : null,
    );
    await refused.send(id, edit, () async {
      await open.change(
        over: edited,
        // In turn by the list's changes.
        send: () => _change(
          over: (shown) => inRow(shown, edited),
          send: (api) async => Channel.fromJson(
            await editChannel(
              api,
              id,
              shown: channel,
              name: name,
              description: description,
              isPrivate: isPrivate,
            ),
          ),
          taken: (said, stored) =>
              inRow(said, (row) => row.withEditResponse(stored)),
        ),
        taken: (said, stored) => said?.withEditResponse(stored),
        shows: () {
          if (!isTheirs()) return;
          _showEditOf(id);
          if (!open.isWaiting) _openEdits.remove(id);
        },
      );
    });
  }

  /// The server said [read] of the open channel. It is shown, and returned,
  /// with what is being changed of it, which a refusal then takes back to [read].
  Channel opened(Channel read) {
    _openEdits[read.id]?.read(read);
    _openMutes[read.id]?.read(read.isChannelMuted);
    final edited = _openEdits[read.id]?.shown;
    final shown = (edited == null ? read : read.withEditResponse(edited))
        .copyWith(
          isChannelMuted:
              _openMutes[read.id]?.shown ?? read.isChannelMuted,
        );
    ref.read(activeChannelProvider.notifier).set(shown);
    return shown;
  }

  /// Shows the open channel [channelId] with what is being changed of it.
  void _showEditOf(String channelId) {
    final active = ref.read(activeChannelProvider);
    final edited = _openEdits[channelId]?.shown;
    if (edited == null || active == null || active.id != channelId) return;
    ref
        .read(activeChannelProvider.notifier)
        .set(active.withEditResponse(edited));
  }

  /// Sets whether [channelId] notifies the signed-in user for every message
  /// or for mentions only: at once in the list and the open channel, then as
  /// the server stored it. Mirrors Open WebUI's ChannelMenu.svelte. When the
  /// request fails it is as it was, and this throws.
  Future<void> updateMuted(String channelId, bool isChannelMuted) async {
    if (ref.read(apiServiceProvider) == null) return;
    final isTheirs = stillHeldForNow();
    final active = ref.read(activeChannelProvider);
    final open = _openMutes[channelId] ??= UnansweredChanges(inTurn: false);
    if (active != null && active.id == channelId && open.said == null) {
      open.read(active.isChannelMuted);
    }
    await open.change(
      over: (_) => isChannelMuted,
      // In turn by the list's changes.
      send: () => _change(
        over: (shown) => _muted(shown, channelId, isChannelMuted),
        send: (api) => api.updateMemberMuteStatus(
          channelId,
          isChannelMuted: isChannelMuted,
        ),
        taken: (said, stored) => _muted(said, channelId, stored),
      ),
      taken: (_, stored) => stored,
      shows: () {
        if (!isTheirs()) return;
        _showMuteOf(channelId);
        if (!open.isWaiting) _openMutes.remove(channelId);
      },
    );
  }

  /// Records whether [channelId] notifies for mentions only, from a
  /// `channel:mute` event. The unread count is kept, as in Open WebUI: it
  /// shows again once the channel is unmuted.
  void setMuted(String channelId, bool isChannelMuted) {
    final listed = _said.where((channel) => channel.id == channelId);
    if (listed.firstOrNull case final channel?) {
      updateChannel(channel.copyWith(isChannelMuted: isChannelMuted));
    } else {
      // A list still loading may bring the channel with its old setting.
      _asked?.outdated = true;
    }
    _openMutes[channelId]?.read(isChannelMuted);
    _showMuteOf(channelId, otherwise: isChannelMuted);
  }

  static List<Channel> _muted(List<Channel> channels, String id, bool muted) =>
      [
        for (final channel in channels)
          channel.id == id ? channel.copyWith(isChannelMuted: muted) : channel,
      ];

  /// Shows the open channel [channelId] muted as its row is. Without a row, as
  /// when it was opened from a notification, by [_openMutes].
  void _showMuteOf(String channelId, {bool? otherwise}) {
    final active = ref.read(activeChannelProvider);
    if (active == null || active.id != channelId) return;
    final listed = state.value?.where((channel) => channel.id == channelId);
    final muted =
        listed?.firstOrNull?.isChannelMuted ??
        _openMutes[channelId]?.shown ??
        otherwise;
    if (muted == null || active.isChannelMuted == muted) return;
    ref
        .read(activeChannelProvider.notifier)
        .set(active.copyWith(isChannelMuted: muted));
  }

  /// The server counts [userCount] members in [channelId].
  void setUserCount(String channelId, int? userCount) {
    for (final channel in _said) {
      if (channel.id == channelId) {
        updateChannel(channel.copyWith(userCount: userCount));
      }
    }
    _showMuteOf(channelId);
  }

  /// Counts one more unread message in [channelId], as a message someone
  /// else posted while the user was not looking at it does. No-op for a
  /// channel the list does not hold.
  void bumpUnread(String channelId, {int? postedAt}) {
    for (final channel in _said) {
      if (channel.id == channelId) {
        updateChannel(
          channel.copyWith(
            unreadCount: channel.unreadCount + 1,
            lastMessageAt: postedAt == null
                ? channel.lastMessageAt
                : max(postedAt, channel.lastMessageAt ?? 0),
          ),
        );
        return;
      }
    }
  }

  /// Clears the unread badge for [channelId] when the user opens it
  /// (reset-on-visit), pairing with the server-side `emitLastReadAt`. No-ops if
  /// the channel is unknown or already read so it never triggers a rebuild
  /// without a real change.
  void markRead(String channelId) {
    for (final channel in _said) {
      if (channel.id == channelId && channel.unreadCount != 0) {
        return updateChannel(channel.copyWith(unreadCount: 0));
      }
    }
  }
}

/// Tracks the currently active/viewed channel, of the session signed in now.
@Riverpod(keepAlive: true)
class ActiveChannel extends _$ActiveChannel {
  @override
  Channel? build() {
    ref.watch(openWebUiAuthSessionEpochProvider);
    return null;
  }

  void set(Channel? channel) => state = channel;

  void clear() => state = null;
}

/// Counts the connection's sign-ins, each of which joins its channels' rooms.
@Riverpod(keepAlive: true)
class ChannelRoomsJoined extends _$ChannelRoomsJoined {
  @override
  int build() => 0;

  void joined() => state += 1;
}

/// What a list of messages knows of whether it holds all there is. Whether its
/// channel is heard, [ChannelSocketHandler.hearing] alone says.
mixin LiveMessages {
  Ref get ref;
  String get channelId;

  Object? _readIn;

  /// Whether the messages held were read in the session signed in now: a read
  /// that fails later leaves them to be shown, and none of another account's.
  bool get holdsOwnMessages =>
      _readIn != null &&
      identical(_readIn, ref.read(openWebUiAuthSessionEpochProvider));

  /// The hearing that has brought every message since the page was read; none
  /// where some may have been missed ([ChannelSocketHandler.hearingFromNow]).
  Object? Function()? _heard;

  ChannelSocketHandler get _listener =>
      ref.read(channelSocketHandlerProvider.notifier);

  Object? get _hearing => _listener.hearing(channelId);

  int _pagesRead = 0;

  /// How often the newest page was read: each time the list starts over.
  int get pagesRead => _pagesRead;

  /// Whether a message may have been missed since the page was read.
  bool get mayHaveMissed {
    final heard = _heard?.call();
    return heard == null || heard != _hearing;
  }

  /// Whether another read would bring what was missed, and all after it: the
  /// channel is heard now, as it was not since the page was read.
  bool get canCatchUp => _hearing != null && mayHaveMissed;

  bool hasMore();
  Future<void> loadMore();

  /// Reads the newest page again; the messages there stay meanwhile.
  void readAgain() => ref.invalidateSelf();
}

/// Fetches paginated messages for a channel using skip/limit
/// pagination.
@Riverpod(keepAlive: true)
class ChannelMessages extends _$ChannelMessages
    with LiveMessages, HeldForAccount<List<ChannelMessage>> {
  static const int _pageSize = 50;
  bool _hasMore = true;
  bool _loadMoreInFlight = false;
  int _buildRequestsInFlight = 0;
  bool _refreshAfterMutation = false;
  int _requestGeneration = 0;

  /// Whether no message is missing between those loaded, newest to oldest.
  bool _whole = false;

  /// When the latest reply heard of in one of the channel's threads was
  /// posted: the page holds none.
  int _replyHeardAt = 0;

  /// The messages that have come and whose data is still being read. While
  /// one is not in the list, nothing counts as seen.
  final _coming = <String>{};

  /// The server and session [_replyHeardAt] is from.
  (Object?, Object?)? _session;

  /// Takes the loaded messages as seen, if they are on screen. A page is as
  /// old as its request, and something may have been posted since: the list
  /// says whether what was shown is all.
  void _noteShown() {
    if (!_whole || state.isLoading || !state.hasValue) return;
    if (!_raiseShown(max(_newestOf(state.requireValue), _replyHeardAt))) return;
    unawaited(ref.read(channelsListProvider.notifier).refresh(quiet: true));
  }

  /// Takes [message] as seen as it arrives, if it is on screen, and with it
  /// the channel as read: only when none before it can have been missed.
  /// Otherwise the list starts over from the newest page, once, and tells.
  void _noteArrived(ChannelMessage message) {
    final socket = ref.read(socketServiceProvider);
    if (socket == null || mayHaveMissed) {
      _whole = false;
      _heard = null;
      // One being read is read again for the message anyway, and a connection
      // that comes back reads it.
      if (_hearing == null || _buildRequestsInFlight != 0) return;
      unawaited(
        Future<void>.microtask(() {
          if (ref.mounted) ref.invalidateSelf();
        }),
      );
      return;
    }
    // With what came while this one's data was read.
    final held = max(_newestOf(state.value ?? const []), _replyHeardAt);
    if (!_raiseShown(max(message.createdAt ?? 0, held))) return;
    sendChannelRead(socket, channelId);
    ref.read(channelsListProvider.notifier).markRead(channelId);
  }

  /// Takes a [reply] in one of the channel's threads as seen as it arrives,
  /// as [_noteArrived] does: Open WebUI counts it as read with the channel on
  /// screen, whether or not its thread is open. One that comes while the page
  /// is read counts once the page is there.
  void noteReply(ChannelMessage reply) {
    _coming.remove(reply.id);
    _replyHeardAt = max(_replyHeardAt, reply.createdAt ?? 0);
    _noteArrived(reply);
  }

  /// Message [messageId] has come, and is shown once its data is read.
  void messageComing(String messageId) => _coming.add(messageId);

  static int _newestOf(List<ChannelMessage> messages) =>
      messages.fold(0, (at, message) => max(at, message.createdAt ?? 0));

  /// Whether the channel is on screen and [newest] goes further than what was
  /// shown, with no message still to come.
  bool _raiseShown(int newest) =>
      _coming.every((id) => state.value?.any((m) => m.id == id) ?? false) &&
      ref.read(shownChannelsProvider).containsValue(channelId) &&
      raiseNewestShown(
        ref.read(newestShownInChannelsProvider),
        channelId,
        newest,
      );

  @override
  Future<List<ChannelMessage>> build(String channelId) async {
    startForAccount();
    // Seen once the channel is on screen and its messages are there,
    // whichever comes second.
    listenSelf((_, _) => _noteShown());
    ref.listen(shownChannelsProvider, (_, shown) {
      if (!shown.containsValue(channelId)) _coming.clear();
      _noteShown();
    });
    // A sign-in renewed on the same connection has missed nothing, and a
    // channel that nobody listens to is read when it is opened again.
    ref.listen(channelRoomsJoinedProvider, (_, _) {
      if (canCatchUp) ref.invalidateSelf();
    });
    _whole = false;
    _heard = null;
    final heard = _listener.hearingFromNow(channelId);
    _hasMore = true;
    _loadMoreInFlight = false;
    _refreshAfterMutation = false;
    _buildRequestsInFlight += 1;
    final generation = ++_requestGeneration;
    final api = ref.watch(apiServiceProvider);
    final authSessionEpoch = ref.watch(openWebUiAuthSessionEpochProvider);
    final session = (api, authSessionEpoch);
    if (session != _session) _replyHeardAt = 0;
    _session = session;
    if (api == null) {
      _buildRequestsInFlight -= 1;
      _whole = true;
      _heard = heard;
      return [];
    }
    // There with the page: what comes after it would move it.
    final unsent = ref.read(channelSendsProvider.notifier).open(channelId);
    try {
      final rawMessages = await api.getChannelMessages(
        channelId,
        limit: _pageSize,
      );
      await unsent;
      if (!_ownsRequest(api, authSessionEpoch, generation)) {
        return state.value ?? const <ChannelMessage>[];
      }
      final messages = rawMessages
          .map((json) => ChannelMessage.fromJson(json))
          .toList();
      if (messages.length < _pageSize) _hasMore = false;
      _whole = true;
      _heard = heard;
      _pagesRead += 1;
      _readIn = authSessionEpoch;
      ref.read(refusedChannelsProvider.notifier).readEnded(channelId);
      ref.read(channelSendsProvider.notifier).read(channelId, null, messages);
      return messages;
    } catch (error) {
      if (_ownsRequest(api, authSessionEpoch, generation)) {
        ref.read(refusedChannelsProvider.notifier).readEnded(channelId, error);
      }
      rethrow;
    } finally {
      _buildRequestsInFlight -= 1;
      _scheduleReplacementFetchIfNeeded(generation);
    }
  }

  void _invalidatePendingFetchForMutation({bool includePagination = false}) {
    if (_buildRequestsInFlight == 0 &&
        (!includePagination || !_loadMoreInFlight)) {
      return;
    }
    _requestGeneration += 1;
    _refreshAfterMutation = true;
    if (includePagination) {
      _loadMoreInFlight = false;
    }
  }

  void _scheduleReplacementFetchIfNeeded(int generation) {
    if (!ref.mounted ||
        !_refreshAfterMutation ||
        generation == _requestGeneration ||
        _buildRequestsInFlight != 0 ||
        _loadMoreInFlight) {
      return;
    }
    _refreshAfterMutation = false;
    unawaited(Future<void>.microtask(ref.invalidateSelf));
  }

  @override
  bool hasMore() => _hasMore;

  bool _ownsRequest(Object api, Object authSessionEpoch, int generation) =>
      ref.mounted &&
      generation == _requestGeneration &&
      identical(ref.read(apiServiceProvider), api) &&
      identical(ref.read(openWebUiAuthSessionEpochProvider), authSessionEpoch);

  /// Loads older messages using skip/limit pagination.
  @override
  Future<void> loadMore() async {
    if (!_hasMore || _loadMoreInFlight) return;
    final current = state.value ?? [];
    if (current.isEmpty) return;

    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    final generation = _requestGeneration;
    _loadMoreInFlight = true;

    try {
      final rawMessages = await api.getChannelMessages(
        channelId,
        skip: current.length,
        limit: _pageSize,
      );
      if (!_ownsRequest(api, authSessionEpoch, generation)) return;
      final older = rawMessages
          .map((json) => ChannelMessage.fromJson(json))
          .toList();
      if (older.length < _pageSize) _hasMore = false;
      final latest = state.value ?? const <ChannelMessage>[];
      state = AsyncValue.data(_appendUniqueOlder(latest, older));
      ref
          .read(channelSendsProvider.notifier)
          .read(channelId, null, older);
    } finally {
      if (generation == _requestGeneration) {
        _loadMoreInFlight = false;
      }
      _scheduleReplacementFetchIfNeeded(generation);
    }
  }

  /// Adds a new message (from send or socket event).
  ///
  /// Deduplicates by ID to prevent double-insertion when the
  /// local send response and the socket event both arrive. Keeps
  /// the list newest-first so async socket hydration cannot reorder
  /// delayed attachment messages ahead of newer messages.
  void prependMessage(ChannelMessage message) {
    _coming.remove(message.id);
    final current = state.value ?? [];
    final index = current.indexWhere((m) => m.id == message.id);
    if (index >= 0) {
      _adoptSender(index, message.user);
      return;
    }
    _noteArrived(message);
    _invalidatePendingFetchForMutation();
    state = AsyncValue.data(_insertNewestFirst(current, message));
  }

  /// Gives the message [messageId] the signed-in [sender] when it has none,
  /// as when the user finished loading after the post was stored.
  void fillSender(String messageId, User sender) {
    final index = (state.value ?? []).indexWhere((m) => m.id == messageId);
    if (index < 0) return;
    _adoptSender(
      index,
      ChannelMessageUser.fromUser(sender),
      onlyFor: sender.id,
    );
  }

  /// A socket event can store a message before the response to its own post
  /// arrives, and the event may name no sender. Take the sender from whichever
  /// copy has one.
  void _adoptSender(int index, ChannelMessageUser? sender, {String? onlyFor}) {
    final current = state.requireValue;
    final existing = current[index];
    if (existing.user != null || sender == null) return;
    if (onlyFor != null && existing.userId != onlyFor) return;
    _invalidatePendingFetchForMutation();
    final next = List<ChannelMessage>.of(current);
    next[index] = existing.copyWith(user: sender);
    state = AsyncValue.data(next);
  }

  /// Updates a message in the list (edit, reaction change).
  ///
  /// The edit endpoint and the `message:update` event carry the bare
  /// `MessageModel` (routers/channels.py): no `user`, reactions or reply
  /// count. A payload without a user keeps those from the message it
  /// replaces, so an edit does not turn the sender into "Unknown" and drop
  /// the reaction chips.
  void updateMessage(ChannelMessage updated) {
    final current = state.value ?? [];
    final index = current.indexWhere((message) => message.id == updated.id);
    if (index < 0) return;
    final previous = current[index];
    updated = _keepingMetadataOfBareUpdate(previous, updated);
    if (previous == updated) return;
    _invalidatePendingFetchForMutation();
    final next = List<ChannelMessage>.of(current);
    next[index] = updated;
    state = AsyncValue.data(next);
  }

  /// Applies [change] to message [id] as the list holds it now: a socket event
  /// can have changed it while the request for the change was under way.
  void changeMessage(
    String id,
    ChannelMessage Function(ChannelMessage message) change,
  ) {
    final message = state.value?.where((m) => m.id == id).firstOrNull;
    if (message != null) updateMessage(change(message));
  }

  /// Removes a message from the list.
  void removeMessage(String messageId) {
    if (_coming.remove(messageId)) _noteShown();
    final current = state.value ?? [];
    if (!current.any((message) => message.id == messageId)) return;
    _invalidatePendingFetchForMutation(includePagination: true);
    state = AsyncValue.data(current.where((m) => m.id != messageId).toList());
  }
}

/// Tracks users currently typing in the active channel.
///
/// Maps user ID to display name. Entries are added when a
/// `typing` socket event arrives and removed after a timeout.
@Riverpod(keepAlive: true)
class ChannelTypingUsers extends _$ChannelTypingUsers {
  @override
  Map<String, String> build() => {};

  /// Marks a user as typing.
  void setTyping(String userId, String userName) {
    state = {...state, userId: userName};
  }

  /// Clears typing status for a user.
  void clearTyping(String userId) {
    final copy = Map<String, String>.from(state);
    copy.remove(userId);
    state = copy;
  }

  /// Clears all typing users (e.g., on channel switch).
  void clear() => state = {};
}

/// The roots of the threads loaded in each channel. A model's reply names
/// only itself as it streams, and the thread it is in need not hang under a
/// message of the channel's loaded page.
@Riverpod(keepAlive: true)
Map<String, Set<String>> loadedThreadRoots(Ref ref) => <String, Set<String>>{};

/// Reads the message that began a thread, for a thread opened by its id.
///
/// The read of one message names a webhook's maker, so a webhook's is taken
/// from its thread, which names the webhook. The server puts the first
/// message behind the oldest replies, so all the replies are skipped.
Future<ChannelMessage?> readThreadRoot(
  ApiService api,
  String channelId,
  String messageId,
) async {
  final json = await api.getChannelMessage(channelId, messageId);
  if (json == null) return null;
  final root = ChannelMessage.fromJson(json);
  if (root.webhookId == null || root.namesItsWebhook) return root;
  try {
    final oldest = await api.getMessageThread(
      channelId,
      messageId,
      skip: root.replyCount,
    );
    final named = oldest
        .map(ChannelMessage.fromJson)
        .where((message) => message.id == messageId)
        .firstOrNull;
    return named == null ? root : root.copyWith(user: named.user);
  } catch (_) {
    return root;
  }
}

/// Fetches thread replies for a parent message.
@Riverpod(keepAlive: true)
class ThreadMessages extends _$ThreadMessages
    with LiveMessages, HeldForAccount<List<ChannelMessage>> {
  static const int _pageSize = 50;
  bool _hasMore = true;
  bool _loadMoreInFlight = false;
  int _buildRequestsInFlight = 0;
  bool _refreshAfterMutation = false;
  int _requestGeneration = 0;

  @override
  Future<List<ChannelMessage>> build(
    String channelId,
    String parentMessageId,
  ) async {
    startForAccount();
    // As the channel's own messages.
    ref.listen(channelRoomsJoinedProvider, (_, _) {
      if (canCatchUp) ref.invalidateSelf();
    });
    final roots = ref.read(loadedThreadRootsProvider);
    (roots[channelId] ??= <String>{}).add(parentMessageId);
    ref.onDispose(() => roots[channelId]?.remove(parentMessageId));
    _heard = null;
    final heard = _listener.hearingFromNow(channelId);
    _hasMore = true;
    _loadMoreInFlight = false;
    _refreshAfterMutation = false;
    _buildRequestsInFlight += 1;
    final generation = ++_requestGeneration;
    final api = ref.watch(apiServiceProvider);
    final authSessionEpoch = ref.watch(openWebUiAuthSessionEpochProvider);
    if (api == null) {
      _buildRequestsInFlight -= 1;
      return [];
    }
    final unsent = ref.read(channelSendsProvider.notifier).open(channelId);
    try {
      final raw = await api.getMessageThread(
        channelId,
        parentMessageId,
        limit: _pageSize,
      );
      await unsent;
      if (!_ownsRequest(api, authSessionEpoch, generation)) {
        return state.value ?? const <ChannelMessage>[];
      }
      final messages = raw
          .map((json) => ChannelMessage.fromJson(json))
          .toList();
      if (messages.length < _pageSize) {
        _hasMore = false;
      }
      _heard = heard;
      _pagesRead += 1;
      _readIn = authSessionEpoch;
      ref
          .read(refusedChannelsProvider.notifier)
          .readEnded(channelId, null, true);
      ref
          .read(channelSendsProvider.notifier)
          .read(channelId, parentMessageId, messages);
      return messages;
    } catch (error) {
      if (_ownsRequest(api, authSessionEpoch, generation)) {
        ref
            .read(refusedChannelsProvider.notifier)
            .readEnded(channelId, error, true);
      }
      rethrow;
    } finally {
      _buildRequestsInFlight -= 1;
      _scheduleReplacementFetchIfNeeded(generation);
    }
  }

  void _invalidatePendingFetchForMutation({bool includePagination = false}) {
    if (_buildRequestsInFlight == 0 &&
        (!includePagination || !_loadMoreInFlight)) {
      return;
    }
    _requestGeneration += 1;
    _refreshAfterMutation = true;
    if (includePagination) {
      _loadMoreInFlight = false;
    }
  }

  void _scheduleReplacementFetchIfNeeded(int generation) {
    if (!ref.mounted ||
        !_refreshAfterMutation ||
        generation == _requestGeneration ||
        _buildRequestsInFlight != 0 ||
        _loadMoreInFlight) {
      return;
    }
    _refreshAfterMutation = false;
    unawaited(Future<void>.microtask(ref.invalidateSelf));
  }

  /// Whether more thread replies are available.
  @override
  bool hasMore() => _hasMore;

  bool _ownsRequest(Object api, Object authSessionEpoch, int generation) =>
      ref.mounted &&
      generation == _requestGeneration &&
      identical(ref.read(apiServiceProvider), api) &&
      identical(ref.read(openWebUiAuthSessionEpochProvider), authSessionEpoch);

  /// Loads older thread replies.
  @override
  Future<void> loadMore() async {
    if (!_hasMore || _loadMoreInFlight) return;
    final current = state.value ?? [];
    if (current.isEmpty) return;
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    final generation = _requestGeneration;
    _loadMoreInFlight = true;
    try {
      final raw = await api.getMessageThread(
        channelId,
        parentMessageId,
        skip: current.length,
        limit: _pageSize,
      );
      if (!_ownsRequest(api, authSessionEpoch, generation)) return;
      final older = raw.map((json) => ChannelMessage.fromJson(json)).toList();
      if (older.length < _pageSize) _hasMore = false;
      final latest = state.value ?? const <ChannelMessage>[];
      state = AsyncValue.data(_appendUniqueOlder(latest, older));
      ref
          .read(channelSendsProvider.notifier)
          .read(channelId, parentMessageId, older);
    } finally {
      if (generation == _requestGeneration) {
        _loadMoreInFlight = false;
      }
      _scheduleReplacementFetchIfNeeded(generation);
    }
  }

  /// Prepends a new reply to the thread.
  void prependMessage(ChannelMessage message) {
    final current = state.value ?? [];
    final index = current.indexWhere((m) => m.id == message.id);
    if (index >= 0) {
      _adoptSender(index, message.user);
      return;
    }
    _invalidatePendingFetchForMutation();
    state = AsyncValue.data(_insertNewestFirst(current, message));
  }

  /// Gives the message [messageId] the signed-in [sender] when it has none,
  /// as when the user finished loading after the post was stored.
  void fillSender(String messageId, User sender) {
    final index = (state.value ?? []).indexWhere((m) => m.id == messageId);
    if (index < 0) return;
    _adoptSender(
      index,
      ChannelMessageUser.fromUser(sender),
      onlyFor: sender.id,
    );
  }

  /// A socket event can store a message before the response to its own post
  /// arrives, and the event may name no sender. Take the sender from whichever
  /// copy has one.
  void _adoptSender(int index, ChannelMessageUser? sender, {String? onlyFor}) {
    final current = state.requireValue;
    final existing = current[index];
    if (existing.user != null || sender == null) return;
    if (onlyFor != null && existing.userId != onlyFor) return;
    _invalidatePendingFetchForMutation();
    final next = List<ChannelMessage>.of(current);
    next[index] = existing.copyWith(user: sender);
    state = AsyncValue.data(next);
  }

  /// Updates a reply in the thread (edit, reaction change).
  ///
  /// A fetch that started before the change may hold the old reply, so it is
  /// marked stale either way; a page of older replies only when the reply is
  /// not loaded yet, since that page skips replies already in the list.
  void updateMessage(ChannelMessage updated) {
    final current = state.value ?? [];
    final index = current.indexWhere((message) => message.id == updated.id);
    _invalidatePendingFetchForMutation(includePagination: index < 0);
    if (index < 0) return;
    updated = _keepingMetadataOfBareUpdate(current[index], updated);
    if (current[index] == updated) return;
    final next = List<ChannelMessage>.of(current);
    next[index] = updated;
    state = AsyncValue.data(next);
  }

  /// Applies [change] to reply [id], as [ChannelMessages.changeMessage] does.
  void changeMessage(
    String id,
    ChannelMessage Function(ChannelMessage message) change,
  ) {
    final message = state.value?.where((m) => m.id == id).firstOrNull;
    if (message != null) updateMessage(change(message));
  }

  /// Removes a reply from the thread, and marks a fetch that may still hold
  /// it stale.
  void removeMessage(String messageId) {
    _invalidatePendingFetchForMutation(includePagination: true);
    final current = state.value ?? [];
    if (!current.any((message) => message.id == messageId)) return;
    state = AsyncValue.data(current.where((m) => m.id != messageId).toList());
  }
}

/// [updated] with what the bare `MessageModel` of an edit cannot carry taken
/// from [previous]: the sender, reactions and reply counts. Only a payload
/// without a sender is bare; a full message replaces the row as it is, but
/// for a webhook's name ([ChannelMessage.webhookId]).
ChannelMessage _keepingMetadataOfBareUpdate(
  ChannelMessage previous,
  ChannelMessage updated,
) {
  if (previous.namesItsWebhook &&
      updated.user != null &&
      !updated.namesItsWebhook) {
    return updated.copyWith(user: previous.user);
  }
  if (updated.user != null || previous.user == null) return updated;
  return updated.copyWith(
    user: previous.user,
    reactions: previous.reactions,
    replyCount: previous.replyCount,
    latestReplyAt: previous.latestReplyAt,
    replyToMessage: updated.replyToMessage ?? previous.replyToMessage,
  );
}

List<ChannelMessage> _insertNewestFirst(
  List<ChannelMessage> messages,
  ChannelMessage message,
) {
  final insertIndex = _newestFirstInsertIndex(messages, message);
  return [
    ...messages.take(insertIndex),
    message,
    ...messages.skip(insertIndex),
  ];
}

List<ChannelMessage> _appendUniqueOlder(
  List<ChannelMessage> current,
  List<ChannelMessage> older,
) {
  final seen = <String>{for (final message in current) message.id};
  return <ChannelMessage>[
    ...current,
    for (final message in older)
      if (seen.add(message.id)) message,
  ];
}

int _newestFirstInsertIndex(
  List<ChannelMessage> messages,
  ChannelMessage message,
) {
  final createdAt = message.createdAt;
  if (createdAt == null) {
    return 0;
  }

  for (var index = 0; index < messages.length; index++) {
    final existingCreatedAt = messages[index].createdAt;
    if (existingCreatedAt == null) {
      continue;
    }
    if (existingCreatedAt < createdAt) {
      return index;
    }
  }
  return messages.length;
}

/// Fetches member list for a channel (first page).
@riverpod
Future<Map<String, dynamic>> channelMembers(Ref ref, String channelId) async {
  final api = ref.watch(apiServiceProvider);
  if (api == null) {
    return {'users': <dynamic>[], 'total': 0};
  }
  return api.getChannelMembers(channelId);
}
