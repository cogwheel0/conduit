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
});

/// Posts messages so that a lost answer is not a second copy.
///
/// Open WebUI has no key that makes a post safe to repeat: `temp_id` comes
/// back only on the socket, and post metadata is dropped. So a post that
/// failed is looked for among the newest messages before it is called
/// failed, and once more before the same message is sent again when that
/// look could not tell.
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

  static const _lookLimit = Duration(seconds: 10);

  /// The stored message. Throws when the server does not have it, or cannot
  /// say: the message is then still the caller's.
  Future<ChannelMessage> post(
    String channelId, {
    required String content,
    String? parentId,
    String? replyToId,
    List<Map<String, dynamic>> files = const [],
  }) async {
    final post = (
      channelId: channelId,
      parentId: parentId,
      replyToId: replyToId,
      content: content,
      fileIds: _idsOf(files),
    );
    final earlier = _unsettled[post];
    if (earlier != null) {
      final taken = await _find(post, earlier);
      if (taken != null) return _settled(post, taken);
    }
    final since =
        earlier ?? _newest(loaded(channelId, parentId) ?? await _latest(post));
    try {
      final json = await _api.postChannelMessage(
        channelId,
        content: content,
        tempId: DateTime.now().microsecondsSinceEpoch.toString(),
        replyToId: replyToId,
        parentId: parentId,
        data: files.isEmpty ? null : {'files': files},
      );
      return _settled(post, ChannelMessage.fromJson(json));
    } catch (error) {
      if (error is DioException &&
          error.type == DioExceptionType.connectionTimeout) {
        rethrow;
      }
      _unsettled[post] = since;
      ChannelMessage? taken;
      try {
        taken = await _find(post, since);
      } catch (_) {
        // Not known: the next send of this message looks first.
      }
      if (taken != null) return _settled(post, taken);
      if (_refused(error)) _unsettled.remove(post);
      rethrow;
    }
  }

  ChannelMessage _settled(_Post post, ChannelMessage message) {
    _unsettled.remove(post);
    return message;
  }

  static bool _refused(Object error) {
    final status = error is DioException ? error.response?.statusCode : null;
    return status != null && status >= 400 && status < 500 && status != 408;
  }

  Future<List<ChannelMessage>> _latest(_Post post) async {
    final parentId = post.parentId;
    final rows =
        await (parentId == null
                ? _api.getChannelMessages(post.channelId)
                : _api.getMessageThread(post.channelId, parentId))
            .timeout(_lookLimit);
    return [for (final row in rows) ChannelMessage.fromJson(row)];
  }

  static String _idsOf(Object? files) => files is List
      ? [
          for (final file in files)
            if (file is Map) file['id'],
        ].join(' ')
      : '';

  static int _newest(List<ChannelMessage> messages) => messages.fold(
    0,
    (newest, message) =>
        (message.createdAt ?? 0) > newest ? message.createdAt! : newest,
  );

  Future<ChannelMessage?> _find(_Post post, int since) async {
    final me = userId();
    if (me == null) throw StateError('the signed-in user is not known yet');
    for (final message in await _latest(post)) {
      if (message.userId == me &&
          message.content == post.content &&
          message.replyToId == post.replyToId &&
          _idsOf(message.data?['files']) == post.fileIds &&
          (message.createdAt ?? 0) > since) {
        return message;
      }
    }
    return null;
  }
}
