import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:conduit_core/utils/steady_stopwatch.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import '../../../models/channel_message.dart';
import '../../../providers/app_providers.dart';
import '../../../services/api_service.dart';
import '../../auth/providers/unified_auth_providers.dart';
import 'channel_providers.dart';

/// Posts to the signed-in account's channels ([ChannelPosts]).
final channelPostsProvider = Provider<ChannelPosts?>((ref) {
  final api = ref.watch(apiServiceProvider);
  ref.watch(openWebUiAuthSessionEpochProvider);
  if (api == null) return null;
  return ChannelPosts(
    api,
    userId: () => ref.read(currentUserProvider2)?.id,
    loaded: (channelId, parentId) {
      final list = parentId == null
          ? channelMessagesProvider(channelId)
          : threadMessagesProvider(channelId, parentId);
      return ref.read(list.exists) ? ref.read(list).value : null;
    },
  );
});

typedef _Post = ({
  String channelId,
  String? parentId,
  String? replyToId,
  String content,
  String fileIds,

  /// The message this is, where its sender names it: another one with the same
  /// words is then another post.
  String? tempId,
});

/// A post that answered a message which is gone by now, and the server's time of the
/// newest message there was as it went out: null where it never did.
typedef FormerAnswer = ({String replyToId, int? after});

/// The ids of [message]'s files, to tell whether two are the same.
String channelFileIds(ChannelMessage message) =>
    ChannelPosts._idsOf(message.data?['files']);

/// Posts messages so that a lost answer is not a second copy.
///
/// Open WebUI has no key that makes a post safe to repeat: `temp_id` comes
/// back only on the socket, and post metadata is dropped. So a post that
/// failed is looked for among the newest messages, and only a look that read
/// all it needed says that the server does not have it ([_find]). Until one
/// does, the same message is looked for again before it is sent again,
/// whatever the server answered to the post: it can store a message and then
/// answer with an error.
class ChannelPosts {
  ChannelPosts(this._api, {required this.userId, required this.loaded});

  final ApiService _api;
  final String? Function() userId;

  /// The messages of a channel, or of a thread, that are already loaded.
  final List<ChannelMessage>? Function(String channelId, String? parentId)
  loaded;

  /// Posts whose fate is not known, with the server's time of the newest
  /// message before each was first sent.
  final _unsettled = <_Post, int>{};

  /// The same message sent twice goes one after the other: a stored row could
  /// be either's while both are out.
  final _running = <_Post, Future<void>>{};

  /// The messages known to be one of ours: no other post is one of them.
  final _taken = <String>{};

  bool isTaken(String messageId) => _taken.contains(messageId);

  /// The messages that the server is known to have, by the [_Post.tempId] of ours
  /// that each is. That one is never posted again: the socket can bring it while it
  /// is looked for, or while its sender waits to send it once more.
  final _found = <String, ChannelMessage>{};

  /// The server has the post [tempId]: it is [message].
  void taken(String tempId, ChannelMessage message) {
    _found[tempId] = message;
    _unsettled.removeWhere((post, _) => post.tempId == tempId);
    _taken.add(message.id);
    _answered = max(_answered, message.createdAt ?? 0);
  }

  /// The server's time of the newest message a post here was answered with:
  /// no later post is that one, though [loaded] may not hold it yet.
  int _answered = 0;

  static const _lookLimit = Duration(seconds: 10);
  static const _page = 50;

  /// The stored message. Throws when the server does not have it, or cannot
  /// say: the message is then still the caller's, who sends it again under the
  /// same [tempId]. [onSend] is told the server's time of the newest message
  /// there is, and the post goes out once it is done. [sentAfter] is what it was
  /// told in an earlier run: what became of that post isn't known here. Where the
  /// message it answers [isGone], it is looked for as an answer and goes out as none:
  /// the server refuses one to a message that is gone. [former] is what it was before
  /// such a change: it can have got there as that.
  Future<ChannelMessage> post(
    String channelId, {
    required String content,
    String? parentId,
    String? replyToId,
    bool isGone = false,
    List<Map<String, dynamic>> files = const [],
    String? tempId,
    int? sentAfter,
    FormerAnswer? former,
    Future<void> Function(int after)? onSend,
  }) async {
    final post = (
      channelId: channelId,
      parentId: parentId,
      replyToId: replyToId,
      content: content,
      fileIds: _idsOf(files),
      tempId: tempId,
    );
    final before = _running[post];
    final done = Completer<void>();
    _running[post] = done.future;
    try {
      await before;
      return await _post(
        post,
        files,
        sentAfter,
        onSend,
        isGone: isGone,
        former: former,
      );
    } finally {
      if (identical(_running[post], done.future)) _running.remove(post);
      done.complete();
    }
  }

  Future<ChannelMessage> _post(
    _Post post,
    List<Map<String, dynamic>> files,
    int? sentAfter,
    Future<void> Function(int after)? onSend, {
    required bool isGone,
    required FormerAnswer? former,
  }) async {
    final earlier = _unsettled[post] ?? sentAfter;
    final was = [
      if (earlier != null) (post: post, since: earlier),
      if (former case (:final replyToId, after: final after?))
        (post: _answering(post, replyToId), since: after),
    ];
    if (await _findAny(was) case final taken?) return _settled(post, taken);
    // As another message than it was, none that is there by now is it: also one that
    // those loaded lack.
    final since = isGone || earlier == null
        ? max(
            _answered,
            _newest(
              (isGone ? null : loaded(post.channelId, post.parentId)) ??
                  (await _rows(post).timeout(_lookLimit))
                      .map(ChannelMessage.fromJson),
            ),
          )
        : earlier;
    if (_found[post.tempId] case final there?) return _settled(post, there);
    if (isGone) {
      _unsettled.remove(post);
      post = _answering(post, null);
    }
    if (onSend != null) {
      await onSend(since);
      // An earlier post of it can have got there meanwhile.
      if (_found[post.tempId] case final there?) return _settled(post, there);
    }
    try {
      final json = await _api.postChannelMessage(
        post.channelId,
        content: post.content,
        tempId: post.tempId ?? clock.now().microsecondsSinceEpoch.toString(),
        replyToId: post.replyToId,
        parentId: post.parentId,
        data: files.isEmpty ? null : {'files': files},
      );
      return _settled(post, ChannelMessage.fromJson(json));
    } catch (error, stackTrace) {
      if (error is DioException &&
          error.type == DioExceptionType.connectionTimeout) {
        rethrow;
      }
      _unsettled[post] = since;
      final ChannelMessage? taken;
      try {
        taken = await _findAny([
          (post: post, since: since),
          ...was.where((it) => it.post != post),
        ]);
      } catch (_) {
        // Not known: the next send of this message looks first.
        Error.throwWithStackTrace(error, stackTrace);
      }
      if (taken != null) return _settled(post, taken);
      // Refused and not there. Any other failure may still be stored late.
      if (_refused(error)) _unsettled.remove(post);
      rethrow;
    }
  }

  ChannelMessage _settled(_Post post, ChannelMessage message) {
    _unsettled.remove(post);
    _taken.add(message.id);
    _answered = max(_answered, message.createdAt ?? 0);
    return message;
  }

  static _Post _answering(_Post post, String? replyToId) => (
    channelId: post.channelId,
    parentId: post.parentId,
    replyToId: replyToId,
    content: post.content,
    fileIds: post.fileIds,
    tempId: post.tempId,
  );

  static bool _refused(Object error) {
    final status = error is DioException ? error.response?.statusCode : null;
    return status != null && status >= 400 && status < 500 && status != 408;
  }

  /// A page of the channel's or thread's messages, newest first.
  Future<List<Map<String, dynamic>>> _rows(_Post post, {int skip = 0}) {
    final parentId = post.parentId;
    return parentId == null
        ? _api.getChannelMessages(post.channelId, skip: skip, limit: _page)
        : _api.getMessageThread(
            post.channelId,
            parentId,
            skip: skip,
            limit: _page,
          );
  }

  static String _idsOf(Object? files) => files is List
      ? [
          for (final file in files)
            if (file is Map) file['id'],
        ].join(' ')
      : '';

  static int _newest(Iterable<ChannelMessage> messages) => messages.fold(
    0,
    (newest, message) =>
        (message.createdAt ?? 0) > newest ? message.createdAt! : newest,
  );

  /// The first of [posts] that is there, each as [_find] says.
  Future<ChannelMessage?> _findAny(
    Iterable<({_Post post, int since})> posts,
  ) async {
    for (final (:post, :since) in posts) {
      if (await _find(post, since) case final found?) return found;
    }
    return null;
  }

  /// [post] among the messages stored after [since], or null when it is not
  /// there. Throws when they could not all be read, one after the other, or
  /// when one that may be it has files that could not be: nothing is known
  /// then.
  Future<ChannelMessage?> _find(_Post post, int since) async {
    final me = userId();
    if (me == null) throw StateError('the signed-in user is not known yet');
    var unread = false;
    Never unknown() => throw StateError('a message\'s files were not read');
    Object? last;
    final limit = steadyStopwatch()..start();
    // Each page starts with the last row of the one before: a message deleted
    // meanwhile moves the rest up, past a page that starts after it.
    for (var skip = 0; ; skip += _page - 1) {
      final rows = await _rows(
        post,
        skip: skip,
      ).timeout(_lookLimit - limit.elapsed);
      if (last != null && !rows.any((row) => row['id'] == last)) {
        throw StateError('the messages moved while they were read');
      }
      for (final row in rows) {
        final message = ChannelMessage.fromJson(row);
        if ((message.createdAt ?? 0) <= since) return unread ? unknown() : null;
        if (_taken.contains(message.id) ||
            message.userId != me ||
            message.content != post.content ||
            message.replyToId != post.replyToId) {
          continue;
        }
        // The list says only that a message has data; it is read by itself.
        if (row['data'] == true) {
          unread |= post.fileIds.isNotEmpty;
        } else if (_idsOf(message.data?['files']) == post.fileIds) {
          return message;
        }
      }
      if (rows.length < _page) return unread ? unknown() : null;
      last = rows.last['id'];
    }
  }
}
