import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:riverpod/riverpod.dart';

import '../../../database/daos/composer_drafts_dao.dart' show ComposerDraftsDao;
import '../../../database/database_provider.dart';
import '../../../models/channel_message.dart';
import '../../../providers/app_providers.dart';
import '../../../utils/debug_logger.dart';
import '../../chat/composer/composer_draft_context.dart';
import '../../chat/composer/composer_draft_store.dart' show draftIsBlank;
import 'channel_answer_gone.dart' show channelDeletedMessagesProvider;

final channelDraftsProvider = Provider<ChannelDrafts>(ChannelDrafts.new);

/// What is kept in the account's database of the message boxes of channels beside
/// their words ([channelDraftContext]), and when all of it goes.
class ChannelDrafts {
  ChannelDrafts(this._ref);

  final Ref _ref;

  /// Beside the boxes' own rows, which go by the ids of channels and messages.
  static const _answers = 'answers';

  /// The next message in [channelId] answers [message], or none.
  Future<void> answer(String channelId, ChannelMessage? message) => _inTurn(
    'answered-message-not-stored',
    (drafts) => storeAnswer(drafts, channelId, message),
  );

  /// [answer] as a part of the caller's own write.
  static Future<void> storeAnswer(
    ComposerDraftsDao drafts,
    String channelId,
    ChannelMessage? message,
  ) => drafts.saveDraft(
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
  );

  /// The message that the words kept for [channelId] answer, as it was then. Without
  /// words there is none.
  Future<ChannelMessage?> answered(String channelId) =>
      _inTurn('answered-message-not-read', (drafts) async {
        final scope = channelDraftScope(channelId);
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
        return null;
      });

  /// [message] of [answered] as its channel has it now: null once it is gone, or may
  /// not be read any more. As it was where the server can't be asked.
  Future<ChannelMessage?> stillThere(
    String channelId,
    ChannelMessage message,
  ) async => switch (await ask(channelId, message.id)) {
    (told: true, :final message) => message,
    _ => message,
  };

  /// Message [id] as the server has it now, null once it is gone or may not be read
  /// any more; or that the server has [told] nothing.
  Future<({bool told, ChannelMessage? message})> ask(
    String channelId,
    String id,
  ) async {
    const unknown = (told: false, message: null);
    final api = _ref.read(apiServiceProvider);
    if (api == null) return unknown;
    try {
      final json = await api.getChannelMessage(channelId, id);
      return (
        told: true,
        message: json == null ? null : ChannelMessage.fromJson(json),
      );
    } on DioException catch (error) {
      return switch (error.response?.statusCode) {
        403 || 404 => (told: true, message: null),
        _ => unknown,
      };
    } catch (_) {
      return unknown;
    }
  }

  /// [channelId] was left or deleted: what is written in it goes along.
  Future<void> channelGone(String channelId) => _inTurn(
    'channel-words-not-deleted',
    (drafts) => drafts.deleteDraftsIn(channelDraftScope(channelId)),
  );

  /// Message [messageId] was deleted: what is written in its thread goes along.
  Future<void> threadGone(String channelId, String messageId) {
    _ref.read(channelDeletedMessagesProvider.notifier).add(messageId);
    return _inTurn(
      'thread-words-not-deleted',
      (drafts) => drafts.deleteDraft(channelDraftScope(channelId), messageId),
    );
  }

  /// After what the boxes stored by now, and before the database closes.
  Future<T?> _inTurn<T>(
    String failure,
    Future<T?> Function(ComposerDraftsDao drafts) work,
  ) async {
    final database = _ref.read(appDatabaseProvider);
    if (database == null) return null;
    T? result;
    try {
      await composerDraftStoreOf(_ref, database).inTurn(
        () async => result = await work(database.composerDraftsDao),
      );
    } catch (error) {
      _log(failure, error);
    }
    return result;
  }

  static void _log(String what, Object error) => DebugLogger.warning(
    what,
    scope: 'channels/drafts',
    data: {'errorType': error.runtimeType.toString()},
  );
}
