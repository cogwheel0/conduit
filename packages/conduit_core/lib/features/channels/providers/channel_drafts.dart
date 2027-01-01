import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:riverpod/riverpod.dart';

import '../../../database/database_provider.dart';
import '../../../models/channel_message.dart';
import '../../../providers/app_providers.dart';
import '../../../utils/debug_logger.dart';
import '../../chat/composer/composer_draft_context.dart';
import '../../chat/composer/composer_draft_store.dart' show draftIsBlank;
import 'channel_providers.dart';

final channelDraftsProvider = Provider<ChannelDrafts>(ChannelDrafts.new);

/// What is kept in the account's database of the message boxes of channels beside
/// their words ([channelDraftContext]), and when all of it goes.
class ChannelDrafts {
  ChannelDrafts(this._ref);

  final Ref _ref;

  /// Beside the boxes' own rows, which go by the ids of channels and messages.
  static const _answers = 'answers';

  /// The next message in [channelId] answers [message], or none.
  Future<void> answer(String channelId, ChannelMessage? message) => _quietly(
    'answered-message-not-stored',
    () async => _ref
        .read(appDatabaseProvider)
        ?.composerDraftsDao
        .saveDraft(
          scope: channelDraftScope(channelId),
          chatId: _answers,
          content: message == null
              ? ''
              : jsonEncode({
                  'id': message.id,
                  'name': ?message.user?.name,
                  'text': message.previewText,
                }),
          updatedAt: clock.now().millisecondsSinceEpoch,
        ),
  );

  /// The message that the words kept for [channelId] answer, as it was then. Without
  /// words there is none.
  Future<ChannelMessage?> answered(String channelId) async {
    final drafts = _ref.read(appDatabaseProvider)?.composerDraftsDao;
    if (drafts == null) return null;
    final scope = channelDraftScope(channelId);
    try {
      final stored = (await drafts.readDraft(scope, _answers))?.content;
      if (stored == null) return null;
      final words = await drafts.readDraft(scope, channelId);
      if (words == null || draftIsBlank(words.content)) {
        await drafts.deleteDraft(scope, _answers);
        return null;
      }
      if (jsonDecode(stored) case {
        'id': final String id,
        'text': final String text,
      } && final Map<String, dynamic> all) {
        return ChannelMessage(
          id: id,
          channelId: channelId,
          content: text,
          user: switch (all['name']) {
            final String name => ChannelMessageUser(id: '', name: name),
            _ => null,
          },
        );
      }
    } catch (error) {
      _log('answered-message-not-read', error);
    }
    return null;
  }

  /// [message] of [answered] as its channel has it now: null once it is gone, or may
  /// not be read any more. As it was where the server can't be asked.
  Future<ChannelMessage?> stillThere(
    String channelId,
    ChannelMessage message,
  ) async {
    try {
      final read = await _ref.read(channelMessagesProvider(channelId).future);
      for (final one in read) {
        if (one.id == message.id) return one;
      }
      final json = await _ref
          .read(apiServiceProvider)
          ?.getChannelMessage(channelId, message.id);
      return json == null ? null : ChannelMessage.fromJson(json);
    } on DioException catch (error) {
      return switch (error.response?.statusCode) {
        403 || 404 => null,
        _ => message,
      };
    } catch (_) {
      return message;
    }
  }

  /// The user left or deleted [channelId]: what is written in it goes along.
  Future<void> channelGone(String channelId) => _quietly(
    'channel-words-not-deleted',
    () async => _ref
        .read(appDatabaseProvider)
        ?.composerDraftsDao
        .deleteDraftsIn(channelDraftScope(channelId)),
  );

  /// Message [messageId] was deleted: what is written in its thread goes along.
  Future<void> threadGone(String channelId, String messageId) => _quietly(
    'thread-words-not-deleted',
    () async => _ref
        .read(appDatabaseProvider)
        ?.composerDraftsDao
        .deleteDraft(channelDraftScope(channelId), messageId),
  );

  Future<void> _quietly(String what, Future<void> Function() change) async {
    try {
      await change();
    } catch (error) {
      _log(what, error);
    }
  }

  static void _log(String what, Object error) => DebugLogger.warning(
    what,
    scope: 'channels/drafts',
    data: {'errorType': error.runtimeType.toString()},
  );
}
