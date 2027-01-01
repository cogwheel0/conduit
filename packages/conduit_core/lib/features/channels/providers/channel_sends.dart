import 'dart:async';
import 'dart:math' show max;

import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/unsent_place.dart';

import 'channel_posts.dart';
import 'channel_providers.dart';

/// A message on its way to the server, or one that didn't get there.
final class ChannelSend {
  const ChannelSend._({
    required this.message,
    required this.channelId,
    required this.after,
    this.there,
    this.failed = false,
    this.wentOut = false,
    this.foundAs,
  });

  /// As it is shown until the server has it. Its id is this device's, and goes
  /// with the post as `temp_id`.
  final ChannelMessage message;
  final String channelId;

  /// It isn't sent, and waits for [ChannelSends.again].
  final bool failed;

  /// The server's time of the newest message there was as it was sent; 0 where
  /// none was known.
  final int after;

  /// The server's time of the newest message there was as it was written, 0
  /// where there was none: known at the latest with the first page read.
  final int? there;

  /// Where it stands among the server's times: at the end while it is on its
  /// way, and as long as [there] isn't known.
  int get _place => failed ? there ?? atTheEnd : atTheEnd;

  /// Whether it left this device once: the server can have it since.
  final bool wentOut;

  /// The server's message a page read while it was out may hold it as: it is
  /// not shown beside that.
  final String? foundAs;

  String get id => message.id;
  String? get parentId => message.parentId;

  ChannelSend _with({
    ChannelMessage? message,
    bool? failed,
    int? after,
    int? there,
    bool? wentOut,
    String? foundAs,
  }) => ChannelSend._(
    message: message ?? this.message,
    channelId: channelId,
    after: after ?? this.after,
    there: there ?? this.there,
    failed: failed ?? this.failed,
    wentOut: wentOut ?? this.wentOut,
    foundAs: foundAs ?? this.foundAs,
  );

  /// Whether [other], the server's, can be this one where nothing names it: the
  /// same words of the same person at the same place, made after it was sent.
  bool _canBe(ChannelMessage other) =>
      wentOut &&
      (other.createdAt ?? 0) > after &&
      other.userId == message.userId &&
      other.content == message.content &&
      other.replyToId == message.replyToId &&
      channelFileIds(other) == channelFileIds(message);
}

/// The messages sent from this device that the server doesn't have, in the
/// order written.
final channelSendsProvider = NotifierProvider<ChannelSends, List<ChannelSend>>(
  ChannelSends.new,
);

/// [held], newest first, with [sends] of the same channel or thread among them:
/// those on their way at the end, and one that wasn't sent where it was then
/// ([ChannelSend._place]).
List<ChannelMessage> withChannelSends(
  List<ChannelMessage> held,
  Iterable<ChannelSend> sends,
) {
  return withUnsent(held, [
    for (final send in sends)
      if (send.foundAs == null) (message: send.message, place: send._place),
  ], (message) => message.createdAt ?? 0);
}

/// A message on its way: the id it has until the server has it
/// ([ChannelSend.id]), and what comes of it.
typedef ChannelSending = ({String id, Future<ChannelMessage> sent});

/// Sends messages to channels, and shows them from the press on.
///
/// The server names one of ours in two ways: the answer belongs to its post,
/// and the socket's event brings the `temp_id` back. Whichever comes first, also
/// after the post counted as failed, puts the server's message in the place of
/// ours. A page of messages names nothing: there the same words of the same
/// person at the same place are taken for ours ([ChannelSend._canBe]).
class ChannelSends extends Notifier<List<ChannelSend>> {
  /// One post at a time for a channel, and for a thread, in the order written.
  final _lines = <(String, String?), Future<void>>{};

  /// What ends each post that is out, before its answer.
  final _named = <String, Completer<ChannelMessage>>{};

  /// Which of ours each message of the server is, by its id.
  final _ours = <String, String>{};

  /// The [ChannelSend.id] message [id] had while it was sent from here.
  String? sentAs(String id) => _ours[id];

  /// Told of a message that counted as not sent, and is there after all.
  final foundLate = <void Function(ChannelSend send)>{};
  int _count = 0;

  @override
  List<ChannelSend> build() {
    ref.watch(openWebUiAuthSessionEpochProvider);
    _lines.clear();
    _named.clear();
    _ours.clear();
    return const [];
  }

  /// Sends [content] and [files]. It completes with the server's message once
  /// that has it, and throws when it doesn't: the message is then shown as not
  /// sent. [replyTo] is the message it answers, [parentId] the thread it is in.
  /// It answers none where [replyToIsThere] says so: the server refuses an answer
  /// to a message that is gone.
  ChannelSending send(
    String channelId, {
    required String content,
    String? parentId,
    ChannelMessage? replyTo,
    Future<bool>? replyToIsThere,
    List<Map<String, dynamic>> files = const [],
  }) {
    final me = ref.read(currentUserProvider2);
    final now = clock.now().microsecondsSinceEpoch;
    final loaded = _loaded(channelId, parentId);
    final there = loaded == null ? null : _newestOf(loaded);
    final send = ChannelSend._(
      channelId: channelId,
      after: there ?? 0,
      there: there,
      message: ChannelMessage(
        id: 'sending-$now-${_count++}',
        channelId: channelId,
        parentId: parentId,
        userId: me?.id,
        user: me == null ? null : ChannelMessageUser.fromUser(me),
        content: content,
        replyToId: replyTo?.id,
        replyToMessage: replyTo,
        data: files.isEmpty ? null : {'files': files},
        createdAt: now * 1000,
        updatedAt: now * 1000,
      ),
    );
    state = [...state, send];
    return (id: send.id, sent: _post(send, replyToIsThere));
  }

  /// Sends the message [id] that wasn't sent once more. The server is asked
  /// first whether it has it after all.
  Future<ChannelMessage> again(String id) {
    final send = _find(id);
    if (send == null || !send.failed) {
      return Future.error(StateError('no message $id waits to be sent'));
    }
    // Behind those sent since.
    state = [
      ...state.where((send) => send.id != id),
      send._with(failed: false),
    ];
    return _post(send);
  }

  /// Lets go of the message [id] that wasn't sent.
  void drop(String id) {
    if (_find(id)?.failed ?? false) {
      state = [...state.where((send) => send.id != id)];
    }
  }

  /// The one that wasn't sent with these words at this place, if there is one.
  String? unsent(
    String channelId, {
    required String content,
    String? parentId,
    String? replyToId,
    List<Map<String, dynamic>> files = const [],
  }) => state
      .where(
        (send) =>
            send.failed &&
            send.channelId == channelId &&
            send.parentId == parentId &&
            send.message.content == content &&
            send.message.replyToId == replyToId &&
            channelFileIds(send.message) ==
                channelFileIds(ChannelMessage(id: '', data: {'files': files})),
      )
      .firstOrNull
      ?.id;

  Future<ChannelMessage> _post(
    ChannelSend send, [
    Future<bool>? replyToIsThere,
  ]) async {
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    bool stillOurs() =>
        ref.mounted &&
        identical(ref.read(openWebUiAuthSessionEpochProvider), session);
    final line = (send.channelId, send.parentId);
    final before = _lines[line];
    final over = Completer<void>();
    _lines[line] = over.future;
    final named = _named[send.id] = Completer<ChannelMessage>();
    try {
      await before;
      if (await replyToIsThere == false && stillOurs()) {
        send = send._with(
          message: send.message.copyWith(replyToId: null, replyToMessage: null),
        );
        _change(send.id, (now) => now._with(message: send.message));
      }
      if (!stillOurs()) throw const OpenWebUiAccountChangedException();
      final posts = ref.read(channelPostsProvider);
      if (posts == null) throw const OpenWebUiNotConnectedException();
      final files = send.message.data?['files'];
      final posted = posts.post(
        send.channelId,
        content: send.message.content,
        parentId: send.parentId,
        replyToId: send.message.replyToId,
        files: [
          if (files is List)
            for (final file in files) file as Map<String, dynamic>,
        ],
        tempId: send.id,
        onSend: (after) => _change(
          send.id,
          (send) => send._with(
            after: send.wentOut ? null : after,
            there: send.there ?? after,
            wentOut: true,
          ),
        ),
      );
      // The event can be the only word of it that comes.
      final message = await Future.any([posted, named.future]);
      if (!stillOurs()) throw const OpenWebUiAccountChangedException();
      _store(send, message);
      return message;
    } catch (_) {
      if (stillOurs()) {
        if (_find(send.id)?.foundAs case final id?) {
          if (_loaded(
                send.channelId,
                send.parentId,
              )?.where((m) => m.id == id).firstOrNull
              case final found?) {
            _settle(send.id, found);
            return found;
          }
        }
        _change(send.id, (send) => send._with(failed: true));
      }
      rethrow;
    } finally {
      _named.remove(send.id);
      if (identical(_lines[line], over.future)) _lines.remove(line);
      over.complete();
    }
  }

  /// The server's [message] in the place of ours.
  void _store(ChannelSend send, ChannelMessage message) {
    final me = ref.read(currentUserProvider2);
    final whole = me == null ? message : message.withSenderIfMissing(me);
    _ours[message.id] = send.id;
    if (send.parentId case final parentId?) {
      final thread = threadMessagesProvider(send.channelId, parentId);
      if (ref.read(thread.exists)) {
        ref.read(thread.notifier).prependMessage(whole);
      }
    } else {
      final channel = channelMessagesProvider(send.channelId);
      if (ref.read(channel.exists)) {
        ref.read(channel.notifier).prependMessage(whole);
      }
    }
    _settle(send.id, whole);
    if (me == null) unawaited(_fillSender(send, message.id));
  }

  /// The user was still loading as their message was stored.
  Future<void> _fillSender(ChannelSend send, String id) async {
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    final User? me;
    try {
      me = await ref.read(currentUserProvider.future);
    } catch (_) {
      return;
    }
    if (me == null ||
        !ref.mounted ||
        !identical(ref.read(openWebUiAuthSessionEpochProvider), session)) {
      return;
    }
    if (send.parentId case final parentId?) {
      final thread = threadMessagesProvider(send.channelId, parentId);
      if (ref.read(thread.exists)) {
        ref.read(thread.notifier).fillSender(id, me);
      }
    } else {
      final channel = channelMessagesProvider(send.channelId);
      if (ref.read(channel.exists)) {
        ref.read(channel.notifier).fillSender(id, me);
      }
    }
  }

  void _settle(String id, ChannelMessage message) {
    ref.read(channelPostsProvider)?.taken(id, message);
    _ours[message.id] = id;
    final send = _find(id);
    state = [...state.where((send) => send.id != id)];
    if (send != null && send.failed) {
      for (final tell in foundLate) {
        tell(send);
      }
    }
  }

  /// The socket names message [id] as ours, under [tempId].
  void named(String? tempId, String id) {
    if (tempId != null && _find(tempId) != null) _ours[id] = tempId;
  }

  /// The socket brings [message], which its list holds by now, under [tempId].
  void heard(String? tempId, ChannelMessage message) {
    final send = tempId == null ? null : _find(tempId);
    if (send == null) return;
    _settle(send.id, message);
    if (_named[send.id] case final named? when !named.isCompleted) {
      named.complete(message);
    }
  }

  /// [messages] were read of a channel, or of the thread [parentId].
  void read(
    String channelId,
    String? parentId,
    Iterable<ChannelMessage> messages,
  ) {
    final posts = ref.read(channelPostsProvider);
    if (state.isEmpty || posts == null) return;
    final matched = {for (final send in state) ?send.foundAs};
    for (final send in [...state]) {
      if (send.channelId != channelId ||
          send.parentId != parentId ||
          send.foundAs != null) {
        continue;
      }
      // Oldest first: those sent first were stored first.
      final found = messages
          .toList()
          .reversed
          .where(
            (m) =>
                !matched.contains(m.id) &&
                !posts.isTaken(m.id) &&
                send._canBe(m),
          )
          .firstOrNull;
      if (found == null) continue;
      matched.add(found.id);
      send.failed
          ? _settle(send.id, found)
          : _change(send.id, (send) => send._with(foundAs: found.id));
    }
    _placeUnsent(channelId, parentId, messages);
  }

  /// One written before any message of its place was known stands behind the
  /// newest of the first [messages] read there, and those written later behind it.
  void _placeUnsent(
    String channelId,
    String? parentId,
    Iterable<ChannelMessage> messages,
  ) {
    final newest = _newestOf(messages);
    for (final send in [...state]) {
      if (send.there == null &&
          send.channelId == channelId &&
          send.parentId == parentId) {
        _change(send.id, (send) => send._with(there: newest));
      }
    }
  }

  ChannelSend? _find(String id) =>
      state.where((send) => send.id == id).firstOrNull;

  void _change(String id, ChannelSend Function(ChannelSend send) change) {
    if (!ref.mounted) return;
    state = [for (final send in state) send.id == id ? change(send) : send];
  }

  List<ChannelMessage>? _loaded(String channelId, String? parentId) {
    if (parentId == null) {
      final channel = channelMessagesProvider(channelId);
      return ref.read(channel.exists) ? ref.read(channel).value : null;
    }
    final thread = threadMessagesProvider(channelId, parentId);
    return ref.read(thread.exists) ? ref.read(thread).value : null;
  }

  static int _newestOf(Iterable<ChannelMessage> messages) =>
      messages.fold(0, (at, message) => max(at, message.createdAt ?? 0));
}
