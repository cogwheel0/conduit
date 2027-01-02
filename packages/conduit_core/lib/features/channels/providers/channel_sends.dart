import 'dart:async';
import 'dart:convert';
import 'dart:math' show max, min;

import 'package:clock/clock.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';
import 'package:synchronized/synchronized.dart';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/unsent_place.dart';

import 'channel_drafts.dart' show channelDraftsProvider;
import 'channel_posts.dart';
import 'channel_providers.dart';

part 'channel_sends_kept.dart';

/// A message on its way to the server, or one that didn't get there.
final class ChannelSend {
  const ChannelSend._({
    required this.message,
    required this.channelId,
    required this.after,
    this.there,
    this.failed = false,
    this.wentOut = false,
    this.isLeft = false,
    this.foundAs,
    this.former,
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

  /// An earlier run of the app left it. The server is asked for it before it is
  /// sent once more.
  final bool isLeft;

  /// The server's message a page read while it was out may hold it as: it is
  /// not shown beside that.
  final String? foundAs;

  /// What it answered, where that is gone and it goes out as an ordinary one now.
  final FormerAnswer? former;

  String get id => message.id;
  String? get parentId => message.parentId;

  ChannelSend _with({
    ChannelMessage? message,
    bool? failed,
    int? after,
    int? there,
    bool? wentOut,
    String? foundAs,
    FormerAnswer? former,
  }) => ChannelSend._(
    message: message ?? this.message,
    channelId: channelId,
    after: after ?? this.after,
    there: there ?? this.there,
    failed: failed ?? this.failed,
    wentOut: wentOut ?? this.wentOut,
    isLeft: isLeft,
    foundAs: foundAs ?? this.foundAs,
    former: former ?? this.former,
  );

  /// Whether [other], the server's, can be this one where nothing names it: the
  /// same words of the same person at the same place, made after it was sent.
  bool _canBe(ChannelMessage other) {
    final since = switch (former) {
      (:final replyToId, :final after) when other.replyToId == replyToId => after,
      _ when other.replyToId == message.replyToId => after,
      _ => null,
    };
    return wentOut &&
        since != null &&
        (other.createdAt ?? 0) > since &&
        other.userId == message.userId &&
        other.content == message.content &&
        channelFileIds(other) == channelFileIds(message);
  }
}

/// The messages sent from this device that the server doesn't have, in the
/// order written. They are stored in the account's database until it has them:
/// neither a quit nor the system that ends the app loses their words. None that
/// is left there is sent by itself, since the server can have it.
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

  /// Told of a message that was written as an answer, and is on the server as an
  /// ordinary one: what it was to answer, [replyToId], is gone.
  final sentAlone = <void Function(ChannelSend send, String replyToId)>{};
  int _count = 0;

  /// Whether what is stored of each channel is here, and brought ([open]).
  final _read = <String, Future<bool>>{};
  final _brought = <String, Future<bool>>{};
  final _writes = <String, Lock>{};

  /// What is stored of a channel as it was read: all of it until it is known who is
  /// signed in, then what isn't theirs or isn't understood.
  final _others = <String, List<Object?>>{};

  /// The ids of all there were, in the order of [state].
  final _order = <String>[];

  /// Those being deleted ([drop]), by their id, until the device has done that: not
  /// shown any more, but the server can still turn out to have one.
  final _going = <String, ChannelSend>{};

  /// The one let go of last ([restore]): until the next is, or nothing is left to undo.
  ChannelSend? _dropped;

  /// The session it was let go of in. [build] can come long after that has changed:
  /// with its next reader.
  Object? _droppedIn;

  @override
  List<ChannelSend> build() {
    ref.watch(openWebUiAuthSessionEpochProvider);
    _lines.clear();
    _named.clear();
    _ours.clear();
    _read.clear();
    _brought.clear();
    _writes.clear();
    _others.clear();
    _going.clear();
    _dropped = null;
    _order.clear();
    return const [];
  }

  bool Function() _sameSession() {
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    return () =>
        ref.mounted &&
        identical(ref.read(openWebUiAuthSessionEpochProvider), session);
  }

  /// Brings what an earlier run left unsent in [channelId] and its threads. It
  /// answers whether that is known: if not, the next call tries again.
  Future<bool> open(String channelId) async =>
      await _once(_read, channelId, _readStored) &&
      await _once(_brought, channelId, _bring);

  static Future<bool> _once(
    Map<String, Future<bool>> done,
    String channelId,
    Future<bool> Function(String channelId) run,
  ) async {
    final going = done[channelId] ??= run(channelId);
    final isDone = await going;
    if (!isDone && identical(done[channelId], going)) done.remove(channelId);
    return isDone;
  }

  Future<bool> _readStored(String channelId) async {
    final ours = _sameSession();
    final String? stored;
    try {
      stored = (await ref
              .read(appDatabaseProvider)
              ?.composerDraftsDao
              .readDraft(_keptScope, channelId))
          ?.content;
    } catch (error) {
      _notKept('unread', error);
      return false;
    }
    if (!ours() || ref.read(appDatabaseProvider) == null) return false;
    if (stored == null) return true;
    Object? all;
    try {
      all = jsonDecode(stored);
    } on FormatException catch (error) {
      _notKept('unreadable', error);
    }
    // Kept as it is where it isn't understood, beside what comes.
    _others[channelId] = all is List ? all : [all ?? stored];
    return true;
  }

  Future<bool> _bring(String channelId) async {
    if (_others[channelId]?.isEmpty ?? true) return true;
    final ours = _sameSession();
    final User? me;
    try {
      me =
          ref.read(currentUserProvider2) ??
          await ref.read(currentUserProvider.future);
    } catch (error) {
      _notKept('nobody-known', error);
      return false;
    }
    if (!ours() || me == null) return false;
    final (left, others) = (<ChannelSend>[], <Object?>[]);
    for (final one in _others[channelId]!) {
      final send = _left(one, channelId, me);
      if (send == null) {
        others.add(one);
      } else if (_find(send.id) == null) {
        left.add(send);
      }
    }
    _others[channelId] = others;
    if (left.isEmpty) return true;
    _order.insertAll(0, [for (final send in left) send.id]);
    state = [...left, ...state];
    // A page can have been read before.
    for (final parentId in {for (final send in left) send.parentId}) {
      if (_loaded(channelId, parentId) case final messages?) {
        read(channelId, parentId, messages);
      }
    }
    return true;
  }

  /// [next] is what the server doesn't have by now. Completes once it is stored.
  Future<void> _put(List<ChannelSend> next) {
    final before = Set<ChannelSend>.identity()..addAll(state);
    final after = Set<ChannelSend>.identity()..addAll(next);
    state = next;
    return Future.wait([
      for (final channelId in {
        for (final send in before.difference(after)) send.channelId,
        for (final send in after.difference(before)) send.channelId,
      })
        _keep(channelId),
    ]);
  }

  /// Stores what the server doesn't have of [channelId], as it is by its turn: also
  /// while it isn't known who is signed in. Nothing is written over what couldn't be
  /// read. It answers whether that is stored now. [onFailed] runs before the next
  /// write of the channel.
  Future<bool> _keep(String channelId, {void Function()? onFailed}) async {
    final ours = _sameSession();
    final isRead = await _once(_read, channelId, _readStored);
    if (!ours()) return false;
    if (!isRead) {
      onFailed?.call();
      return false;
    }
    return (_writes[channelId] ??= Lock()).synchronized(() async {
      final drafts = ours()
          ? ref.read(appDatabaseProvider)?.composerDraftsDao
          : null;
      if (drafts == null) return false;
      final waiting = [
        ...?_others[channelId],
        for (final send in state)
          if (send.channelId == channelId) _kept(send),
      ];
      try {
        await drafts.saveDraft(
          scope: _keptScope,
          chatId: channelId,
          content: waiting.isEmpty ? '' : jsonEncode(waiting),
          updatedAt: clock.now().millisecondsSinceEpoch,
        );
        return true;
      } catch (error) {
        _notKept('unstored', error);
        if (ours()) onFailed?.call();
        return false;
      }
    });
  }

  /// Once the writes of [channelId] asked for by now are over.
  @visibleForTesting
  Future<void> stored(String channelId) async {
    await _read[channelId];
    await _writes[channelId]?.synchronized(() {});
  }

  /// The user left or deleted [channelId]: what wasn't sent there goes with it.
  Future<void> forget(String channelId) async {
    final ours = _sameSession();
    if (!await open(channelId)) {
      if (!ours()) return;
      // It need not be read to go.
      _read[channelId] = _brought[channelId] = Future.value(true);
    }
    if (!ours()) return;
    // Also what isn't theirs or isn't understood.
    _others.remove(channelId);
    _going.removeWhere((_, send) => send.channelId == channelId);
    if (_dropped?.channelId == channelId) _dropped = null;
    state = [
      for (final send in state)
        if (send.channelId != channelId) send,
    ];
    await _keepOrLater(channelId);
  }

  /// Stores what there is of [channelId]: where that fails, it is tried until it is
  /// done, and nobody waits for it.
  Future<void> _keepOrLater(String channelId) async {
    final ours = _sameSession();
    if (!await _keep(channelId) && ours()) unawaited(_keepLater(channelId));
  }

  Future<void> _keepLater(String channelId) async {
    final ours = _sameSession();
    // Without a database nothing is kept.
    for (
      var wait = 1;
      ours() && ref.read(appDatabaseProvider) != null;
      wait = min(2 * wait, 60)
    ) {
      await Future<void>.delayed(Duration(seconds: wait));
      if (!ours() || await _keep(channelId)) return;
    }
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
    _order.add(send.id);
    unawaited(_put([...state, send]));
    return (id: send.id, sent: _post(send, replyToIsThere));
  }

  /// Sends the message [id] that wasn't sent once more. The server is asked
  /// first whether it has it after all, and whether the message it answers is there.
  Future<ChannelMessage> again(String id) {
    final send = _find(id);
    if (send == null || !send.failed) {
      return Future.error(StateError('no message $id waits to be sent'));
    }
    // Behind those sent since.
    _order
      ..remove(id)
      ..add(id);
    unawaited(
      _put([
        ...state.where((send) => send.id != id),
        send._with(failed: false),
      ]),
    );
    final replyToId = send.message.replyToId;
    return _post(
      send,
      replyToId == null
          ? null
          : ref
                .read(channelDraftsProvider)
                .stillThere(send.channelId, ChannelMessage(id: replyToId))
                .then((message) => message != null),
    );
  }

  /// Lets go of the message [id] that wasn't sent. It answers whether it is gone: one
  /// that couldn't be deleted on the device would be back after the next start, so it is
  /// there again at once.
  Future<bool> drop(String id) async {
    final at = state.indexWhere((send) => send.id == id && send.failed);
    if (at < 0) return true;
    final send = _dropped = _going[id] = state[at];
    _droppedIn = ref.read(openWebUiAuthSessionEpochProvider);
    state = [...state]..removeAt(at);
    var isBack = false;
    await _keep(
      send.channelId,
      onFailed: () {
        // Without a database nothing is kept.
        if (ref.read(appDatabaseProvider) == null) return;
        if (_going[id] != send) {
          // It arrived meanwhile, or its channel was left: gone all the same.
          unawaited(_keepOrLater(send.channelId));
          return;
        }
        isBack = _putBack(send);
      },
    );
    if (_going[id] == send) _going.remove(id);
    return !isBack;
  }

  /// Undoes [drop] of the message [id], the last one: it is there again as it was, at its
  /// place. It answers whether it is.
  Future<bool> restore(String id) async {
    final send = _dropped;
    if (send == null ||
        send.id != id ||
        !identical(_droppedIn, ref.read(openWebUiAuthSessionEpochProvider))) {
      return false;
    }
    final isBack = _putBack(send);
    await _keepOrLater(send.channelId);
    return isBack;
  }

  /// Shows [send] again, which was being let go of. It answers whether it is there: a page
  /// read meanwhile can have it.
  bool _putBack(ChannelSend send) {
    if (_dropped?.id == send.id) _dropped = null;
    _going.remove(send.id);
    final place = _order.indexOf(send.id);
    state = [
      ...state.where((it) => _order.indexOf(it.id) < place),
      send,
      ...state.where((it) => _order.indexOf(it.id) > place),
    ];
    if (_loaded(send.channelId, send.parentId) case final messages?) {
      read(send.channelId, send.parentId, messages);
    }
    return _find(send.id) != null;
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
            (send.message.replyToId == replyToId ||
                replyToId != null && send.former?.replyToId == replyToId) &&
            channelFileIds(send.message) ==
                channelFileIds(ChannelMessage(id: '', data: {'files': files})),
      )
      .firstOrNull
      ?.id;

  Future<ChannelMessage> _post(
    ChannelSend send, [
    Future<bool>? replyToIsThere,
  ]) async {
    final stillOurs = _sameSession();
    final line = (send.channelId, send.parentId);
    final before = _lines[line];
    final over = Completer<void>();
    _lines[line] = over.future;
    final named = _named[send.id] = Completer<ChannelMessage>();
    try {
      await before;
      final replyToId = send.message.replyToId;
      final isGone = replyToId != null && await replyToIsThere == false;
      if (!stillOurs()) throw const OpenWebUiAccountChangedException();
      final posts = ref.read(channelPostsProvider);
      if (posts == null) throw const OpenWebUiNotConnectedException();
      final files = send.message.data?['files'];
      final posted = posts.post(
        send.channelId,
        content: send.message.content,
        parentId: send.parentId,
        replyToId: replyToId,
        isGone: isGone,
        files: [
          if (files is List)
            for (final file in files) file as Map<String, dynamic>,
        ],
        tempId: send.id,
        sentAfter: send.isLeft && send.wentOut ? send.after : null,
        former: send.former,
        // Stored before it goes out: it can be the last that this run does.
        onSend: (after) => _change(
          send.id,
          (send) => send._with(
            message: isGone
                ? send.message.copyWith(replyToId: null, replyToMessage: null)
                : null,
            former: isGone
                ? (
                    replyToId: replyToId,
                    after: send.wentOut ? send.after : null,
                  )
                : null,
            after: after,
            there: send.there ?? after,
            wentOut: true,
          ),
        ),
      );
      // The event can be the only word of it that comes.
      final message = await Future.any([posted, named.future]);
      if (!stillOurs()) throw const OpenWebUiAccountChangedException();
      return _store(send, message);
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

  /// The server's [message] in the place of ours, with its sender, whom the answer to
  /// a post doesn't name.
  ChannelMessage _store(ChannelSend send, ChannelMessage message) {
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
    return whole;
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
    if (_dropped?.id == id) _dropped = null;
    _ours[message.id] = id;
    final send = _find(id) ?? _going.remove(id);
    unawaited(_put([...state.where((send) => send.id != id)]));
    if (send == null) return;
    if (send.former case (:final replyToId, after: _)
        when message.replyToId == null) {
      for (final tell in sentAlone) {
        tell(send, replyToId);
      }
    }
    if (send.failed) {
      for (final tell in foundLate) {
        tell(send);
      }
    }
  }

  /// The socket names message [id] as ours, under [tempId].
  void named(String? tempId, String id) {
    if (tempId != null && (_find(tempId) ?? _going[tempId]) != null) {
      _ours[id] = tempId;
    }
  }

  /// The socket brings [message], which its list holds by now, under [tempId].
  void heard(String? tempId, ChannelMessage message) {
    if (tempId != null && _dropped?.id == tempId) _dropped = null;
    final send = tempId == null ? null : _find(tempId) ?? _going[tempId];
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

  Future<void> _change(
    String id,
    ChannelSend Function(ChannelSend send) change,
  ) async {
    if (!ref.mounted || _find(id) == null) return;
    await _put([for (final send in state) send.id == id ? change(send) : send]);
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
