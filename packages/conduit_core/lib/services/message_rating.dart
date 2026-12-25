import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/server_version_compat.dart';

import 'api_service.dart';

/// What a rating says beyond the thumb, as Open WebUI's rating panel
/// (`RateComment.svelte`) saves it in the message's `annotation`: a score
/// out of ten (`details.rating`), one reason and a comment.
@immutable
final class MessageRatingDetails {
  const MessageRatingDetails({this.score, this.reason, this.comment});

  /// 1 to 10: 6 to 10 for a thumb up, 1 to 5 for a thumb down, as the web
  /// client offers them.
  final int? score;

  /// Open WebUI's reason key (`accurate_information`, `too_verbose`, ...).
  final String? reason;
  final String? comment;

  static MessageRatingDetails _of(Map<String, dynamic> annotation) {
    final details = annotation['details'];
    final score = details is Map ? details['rating'] : null;
    String? text(Object? value) =>
        value is String && value.trim().isNotEmpty ? value : null;
    return MessageRatingDetails(
      score: score is num ? score.toInt() : null,
      reason: text(annotation['reason']),
      comment: text(annotation['comment']),
    );
  }
}

/// An answer's rating as it is stored: the thumb (1, -1, or null for none)
/// and what was said with it.
@immutable
final class MessageRatingState {
  const MessageRatingState({this.rating, required this.details});

  final int? rating;
  final MessageRatingDetails details;
}

/// The server kept its own copy of an answer it holds as unfinished: Open
/// WebUI keeps such an answer as it stored it, whatever is written over it,
/// so a rating (or its removal) did not reach the message.
final class RatingNotStored extends StateError {
  RatingNotStored(String messageId)
    : super('the server kept its copy of message $messageId');
}

/// The answer was deleted as its rating was written.
final class _AnswerDeleted extends StateError {
  _AnswerDeleted(String messageId) : super('message $messageId was deleted');
}

/// The scores a thumb allows: a thumb up is 6 to 10, a thumb down 1 to 5.
bool scoreFitsRating(int score, int rating) =>
    rating == 1 ? score >= 6 && score <= 10 : score >= 1 && score <= 5;

/// Rates an answer the way Open WebUI's web client does.
///
/// Two records change, and both have to: the evaluation (what the
/// leaderboard and the admin's feedback list read) and the message's own
/// `annotation` and `feedbackId` in the chat (what every client reads to
/// show the thumb). Rating twice updates the same evaluation rather than
/// filing a second one, which is what `feedbackId` is for.
///
/// Mirrors `feedbackHandler` in `ResponseMessage.svelte`, including its
/// order: the evaluation first, because the message needs its id.
class MessageRating {
  const MessageRating(this._api);

  final ApiService _api;

  /// Each account's rating changes (one [ApiService] per account), run one
  /// at a time per chat, in the order they were asked: a write can post the
  /// whole chat, so a change of one answer never writes over another's,
  /// and a removal never overtakes the rating before it.
  static final Expando<Map<String, Future<void>>> _queues = Expando();

  /// Runs [run] once every earlier change in the same chat has ended.
  Future<T> _inTurn<T>(String chatId, Future<T> Function() run) {
    final queues = _queues[_api] ??= <String, Future<void>>{};
    final result = (queues[chatId] ?? Future<void>.value()).then((_) => run());
    final Future<void> tail = result.then<void>((_) {}, onError: (_) {});
    queues[chatId] = tail;
    tail.whenComplete(() {
      if (identical(queues[chatId], tail)) queues.remove(chatId);
    });
    return result;
  }

  /// What [messageId] in [chatId] was rated, as the server has it now.
  Future<MessageRatingState> read({
    required String chatId,
    required String messageId,
  }) async {
    final annotation = _map(
      (await _open(chatId, messageId)).message['annotation'],
    );
    final rating = annotation['rating'];
    return MessageRatingState(
      rating: rating is num && (rating == 1 || rating == -1)
          ? rating.toInt()
          : null,
      details: MessageRatingDetails._of(annotation),
    );
  }

  /// Rates [messageId] in [chatId]: 1 for up, -1 for down. With [details]
  /// (the rating sheet), they replace what was said before; without, a
  /// changed thumb clears the reason and score given for the old one, as
  /// the web client does. A chat write that fails after the evaluation was
  /// filed leaves that record on the server named by no message; the next
  /// rating files another.
  Future<void> rate({
    required String chatId,
    required String messageId,
    required int rating,
    MessageRatingDetails? details,
  }) async {
    if (rating != 1 && rating != -1) {
      throw ArgumentError.value(rating, 'rating', 'must be 1 or -1');
    }
    final score = details?.score;
    if (score != null && !scoreFitsRating(score, rating)) {
      throw ArgumentError.value(score, 'score', 'does not fit the thumb');
    }
    return _inTurn(chatId, () => _rate(chatId, messageId, rating, details));
  }

  Future<void> _rate(
    String chatId,
    String messageId,
    int rating,
    MessageRatingDetails? details,
  ) async {
    final (:raw, chat: _, history: _, :messages, :message) = await _open(
      chatId,
      messageId,
    );

    final previous = _map(message['annotation']);
    final annotation = <String, dynamic>{
      ...previous,
      'rating': rating,
      if (details != null) ...<String, dynamic>{
        'reason': details.reason,
        'comment': details.comment,
        'details': <String, dynamic>{'rating': details.score},
      }
      // A changed verdict clears the reason given for the old one.
      else if (previous['rating'] != rating) ...<String, dynamic>{
        'reason': null,
        'details': null,
      },
    };

    final siblings = _siblingIds(messages, message, messageId);
    final feedback = <String, dynamic>{
      'type': 'rating',
      'data': <String, dynamic>{
        ...annotation,
        'model_id': message['selectedModelId'] ?? message['model'],
        if (siblings.isNotEmpty)
          'sibling_model_ids': <Object?>[
            for (final id in siblings)
              _map(messages[id])['selectedModelId'] ??
                  _map(messages[id])['model'],
          ],
      },
      'meta': <String, dynamic>{
        'arena': message['arena'] ?? false,
        'model_id': message['model'],
        'message_id': messageId,
        'message_index': _depth(messages, messageId),
        'chat_id': chatId,
      },
      'snapshot': <String, dynamic>{'chat': raw},
    };

    // The annotation is saved even when filing the evaluation fails: the
    // user's thumb is their record of what they thought, and the server
    // refusing an evaluation (evaluations turned off, say) is no reason to
    // lose it. The failure is still reported afterwards.
    Object? failure;
    StackTrace? failureTrace;
    String? filed;
    try {
      Map<String, dynamic>? saved;
      final existing = message['feedbackId'];
      if (existing is String && existing.isNotEmpty) {
        saved = await _api.updateFeedback(existing, feedback);
      }
      if (saved == null) {
        saved = await _api.createFeedback(feedback);
        if (saved['id'] case final String id) filed = id;
      }
      if (saved['id'] case final String id) message['feedbackId'] = id;
    } on Object catch (error, trace) {
      failure = error;
      failureTrace = trace;
    }

    final left = await _setRating(
      chatId,
      messageId,
      annotation: annotation,
      feedbackId: message['feedbackId'],
    );
    // The server keeps an unfinished answer as it stored it: a rating, or
    // what was said with it, that it kept out is not reported as saved.
    final Map<String, dynamic> stored;
    try {
      stored = await _readBack(chatId, messageId, left);
    } on _AnswerDeleted {
      if (filed != null) await _api.deleteFeedback(filed);
      rethrow;
    }
    if (!const DeepCollectionEquality().equals(
          stored['annotation'],
          annotation,
        ) ||
        stored['feedbackId'] != message['feedbackId']) {
      throw RatingNotStored(messageId);
    }

    if (failure != null) Error.throwWithStackTrace(failure, failureTrace!);
  }

  /// Takes the rating off [messageId] in [chatId]: the message's thumb and
  /// what was said with it, then its evaluation. Open WebUI's client never
  /// removes a rating; this leaves the message as one never rated.
  ///
  /// The message is cleared first, and the evaluation deleted only once the
  /// chat reads back cleared (the server keeps an unfinished answer as it
  /// stored it: [RatingNotStored]), so the message never names an
  /// evaluation that is gone. When the delete or that read fails, the thumb
  /// goes back only on the server's word that the evaluation is still there
  /// (and only while the message is still cleared); in any doubt the answer
  /// stays unrated. A refused delete whose restore also fails leaves one
  /// evaluation record on the server named by no message.
  Future<void> remove({required String chatId, required String messageId}) =>
      _inTurn(chatId, () => _remove(chatId, messageId));

  Future<void> _remove(String chatId, String messageId) async {
    final rated = (await _open(chatId, messageId)).message;
    final annotation = rated['annotation'];
    final named = rated['feedbackId'];
    final feedbackId = named is String && named.isNotEmpty ? named : null;
    final cleared =
        rated.containsKey('annotation') || rated.containsKey('feedbackId');
    if (!cleared) return;
    final left = await _setRating(
      chatId,
      messageId,
      annotation: null,
      feedbackId: null,
    );
    if (feedbackId == null) {
      // A thumb with no evaluation: removed only if the clear landed.
      await _requireCleared(chatId, messageId, left);
      return;
    }
    try {
      await _requireCleared(chatId, messageId, left);
      // Already gone is as good as deleted.
      await _api.deleteFeedback(feedbackId);
    } on RatingNotStored {
      rethrow;
    } on Object {
      // A reply lost on the way back may hide a delete that landed: the
      // thumb goes back only if the server says the evaluation is there.
      var there = false;
      try {
        there = await _api.feedbackExists(feedbackId);
      } on Object {
        // Unknown: the answer stays unrated.
      }
      if (!there) return;
      try {
        await _restoreIfCleared(
          chatId,
          messageId,
          annotation: annotation,
          feedbackId: feedbackId,
        );
      } on Object catch (error, stackTrace) {
        DebugLogger.error(
          'rating-restore-failed',
          scope: 'chat/rating',
          error: error,
          stackTrace: stackTrace,
        );
      }
      rethrow;
    }
  }

  /// Reads [messageId] back: [RatingNotStored] if the server kept its
  /// rating.
  Future<void> _requireCleared(
    String chatId,
    String messageId,
    bool left,
  ) async {
    final message = await _readBack(chatId, messageId, left);
    if (message.containsKey('feedbackId') ||
        message.containsKey('annotation')) {
      throw RatingNotStored(messageId);
    }
  }

  /// Puts [annotation] and [feedbackId] back on [messageId] if it is still
  /// cleared; false when a newer rating is on it by then.
  Future<bool> _restoreIfCleared(
    String chatId,
    String messageId, {
    required Object? annotation,
    required String feedbackId,
  }) async {
    final alone = await _mergesFields();
    final (raw: _, :chat, :history, :messages, :message) = await _open(
      chatId,
      messageId,
    );
    if (message.containsKey('annotation') ||
        message.containsKey('feedbackId')) {
      return false;
    }
    if (annotation != null) message['annotation'] = annotation;
    message['feedbackId'] = feedbackId;
    if (alone) {
      await _saveAlone(chatId, messageId, message);
      await _readBack(chatId, messageId, _leavesOut(message));
    } else {
      await _save(chatId, chat, history, messages, messageId, message);
    }
    return true;
  }

  /// Sets [messageId]'s `annotation` and `feedbackId` (null takes one off)
  /// on the chat as the server holds it now, read just before: never on a
  /// copy read before another wait, which would undo what changed since.
  /// Answers what [_readBack] needs to know.
  Future<bool> _setRating(
    String chatId,
    String messageId, {
    required Object? annotation,
    required Object? feedbackId,
  }) async {
    final alone = await _mergesFields();
    final (raw: _, :chat, :history, :messages, :message) = await _open(
      chatId,
      messageId,
    );
    if (annotation == null) {
      message.remove('annotation');
    } else {
      message['annotation'] = annotation;
    }
    if (feedbackId == null) {
      message.remove('feedbackId');
    } else {
      message['feedbackId'] = feedbackId;
    }
    if (alone) {
      await _saveAlone(chatId, messageId, message);
      return _leavesOut(message);
    }
    await _save(chatId, chat, history, messages, messageId, message);
    return false;
  }

  /// Whether [_saveAlone] leaves out something of [message] that tells
  /// [_readBack] whether it was still there.
  static bool _leavesOut(Map<String, dynamic> message) =>
      message['model'] != null || _hasText(message);

  static bool _hasText(Map<String, dynamic> message) =>
      '${message['content'] ?? ''}'.isNotEmpty;

  /// [messageId] as the server has it after it was written. [left]: it was
  /// written without its model or text ([_leavesOut]). With neither of them
  /// now, nor a place, it was deleted at that moment and made anew, and goes
  /// again.
  Future<Map<String, dynamic>> _readBack(
    String chatId,
    String messageId,
    bool left,
  ) async {
    final (raw: _, chat: _, :history, messages: _, :message) = await _open(
      chatId,
      messageId,
    );
    if (left && message['parentId'] == null && !_leavesOut(message)) {
      await _api.deleteConversationMessage(chatId, messageId);
      // Without a place it had the server choose another branch to show.
      if (history['currentId'] case final String end when end != messageId) {
        await _api.updateChatRaw(chatId, {
          'history': {'currentId': end},
        });
      }
      throw _AnswerDeleted(messageId);
    }
    return message;
  }

  /// Whether the server says that it takes a message without all its fields.
  /// Asked each time: one that went back to an older version would lose the
  /// rest of the chat.
  Future<bool> _mergesFields() async {
    try {
      final config = await _api
          .getBackendConfig(withAudio: false)
          .timeout(const Duration(seconds: 5));
      return ServerVersionCompat.mergesMessageFields(config?.version);
    } on Object {
      return false;
    }
  }

  /// Writes [message] back and nothing else, so that a message deleted since
  /// the chat was read is not sent again. Without its place, its text and its
  /// model, which stay as the server has them by now. The rest has to go too:
  /// the server replaces as one what has no column of its own, and passes
  /// over a message without a role as it looks for the end of the chat.
  Future<void> _saveAlone(
    String chatId,
    String messageId,
    Map<String, dynamic> message,
  ) => _api.updateChatRaw(chatId, {
    'history': {
      'messages': {
        messageId: {
          for (final MapEntry(:key, :value) in message.entries)
            if (!const {
              'parentId',
              'childrenIds',
              'content',
              'output',
              'model',
            }.contains(key))
              key: value,
        },
      },
    },
  });

  Future<
    ({
      Map<String, dynamic> raw,
      Map<String, dynamic> chat,
      Map<String, dynamic> history,
      Map<String, dynamic> messages,
      Map<String, dynamic> message,
    })
  >
  _open(String chatId, String messageId) async {
    final raw = await _api.getChatRaw(chatId);
    if (raw == null) throw StateError('no chat $chatId');
    final chat = _map(raw['chat']);
    final history = _map(chat['history']);
    final messages = _map(history['messages']);
    final original = messages[messageId];
    if (original is! Map) throw StateError('no message $messageId');
    return (
      raw: raw,
      chat: chat,
      history: history,
      messages: messages,
      message: Map<String, dynamic>.from(original),
    );
  }

  /// Writes [message] back into the chat, in the tree and in the flat list
  /// older clients read, kept in step with it.
  Future<void> _save(
    String chatId,
    Map<String, dynamic> chat,
    Map<String, dynamic> history,
    Map<String, dynamic> messages,
    String messageId,
    Map<String, dynamic> message,
  ) async {
    messages[messageId] = message;
    history['messages'] = messages;
    chat['history'] = history;
    if (chat['messages'] case final List<dynamic> flat) {
      chat['messages'] = <Object?>[
        for (final entry in flat)
          if (entry is Map && entry['id'] == messageId)
            <String, dynamic>{
              for (final field in Map<String, dynamic>.from(entry).entries)
                if (field.key != 'annotation' && field.key != 'feedbackId')
                  field.key: field.value,
              if (message['annotation'] != null)
                'annotation': message['annotation'],
              if (message['feedbackId'] != null)
                'feedbackId': message['feedbackId'],
            }
          else
            entry,
      ];
    }
    await _api.updateChatRaw(chatId, chat);
  }

  /// The other answers to the same question, which the leaderboard counts
  /// this one as having beaten or lost to.
  static List<String> _siblingIds(
    Map<String, dynamic> messages,
    Map<String, dynamic> message,
    String messageId,
  ) {
    final parent = messages[message['parentId']];
    if (parent is! Map) return const <String>[];
    final children = parent['childrenIds'];
    if (children is! List || children.length < 2) return const <String>[];
    return <String>[
      for (final id in children)
        if ('$id' != messageId) '$id',
    ];
  }

  /// How many messages lead to [messageId], itself included -- the web
  /// client's `createMessagesList(history, id).length`.
  static int _depth(Map<String, dynamic> messages, String messageId) {
    var depth = 0;
    Object? id = messageId;
    final seen = <Object?>{};
    while (id != null && seen.add(id)) {
      final message = messages[id];
      if (message is! Map) break;
      depth++;
      id = message['parentId'];
    }
    return depth;
  }

  static Map<String, dynamic> _map(Object? value) =>
      value is Map ? Map<String, dynamic>.from(value) : <String, dynamic>{};
}
