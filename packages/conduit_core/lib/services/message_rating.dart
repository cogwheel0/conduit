import 'package:meta/meta.dart';

import 'package:conduit_core/utils/debug_logger.dart';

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

/// The server kept the rating on an answer it holds as unfinished: Open WebUI
/// keeps such an answer as it stored it, whatever is written over it.
final class RatingNotCleared extends StateError {
  RatingNotCleared(String messageId)
    : super('the server kept the rating on message $messageId');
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

  /// Each account's rating changes, run one at a time per answer, in the
  /// order they were asked: a removal never overtakes the rating before it.
  static final Expando<Map<String, Future<void>>> _queues = Expando();

  /// Evaluations an account filed, or failed to delete, that no message
  /// names (the write that would name or clear it failed): the next rating
  /// of that answer updates one rather than filing another, and the next
  /// removal deletes it.
  static final Expando<Map<String, String>> _unnamed = Expando();

  Map<String, String> get _remembered => _unnamed[_api] ??= <String, String>{};

  /// Runs [run] once every earlier change of the same answer has ended.
  Future<T> _inTurn<T>(
    String chatId,
    String messageId,
    Future<T> Function() run,
  ) {
    final queues = _queues[_api] ??= <String, Future<void>>{};
    final key = _key(chatId, messageId);
    final result = (queues[key] ?? Future<void>.value()).then((_) => run());
    final Future<void> tail = result.then<void>((_) {}, onError: (_) {});
    queues[key] = tail;
    tail.whenComplete(() {
      if (identical(queues[key], tail)) queues.remove(key);
    });
    return result;
  }

  static String _key(String chatId, String messageId) => '$chatId/$messageId';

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
  /// the web client does.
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
    return _inTurn(
      chatId,
      messageId,
      () => _rate(chatId, messageId, rating, details),
    );
  }

  Future<void> _rate(
    String chatId,
    String messageId,
    int rating,
    MessageRatingDetails? details,
  ) async {
    final key = _key(chatId, messageId);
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
    try {
      Map<String, dynamic>? saved;
      final named = message['feedbackId'];
      final existing = named is String && named.isNotEmpty
          ? named
          : _remembered[key];
      if (existing != null) {
        saved = await _api.updateFeedback(existing, feedback);
      }
      saved ??= await _api.createFeedback(feedback);
      if (saved['id'] case final String id) {
        message['feedbackId'] = id;
        // Remembered until the message names it.
        _remembered[key] = id;
      }
    } on Object catch (error, trace) {
      failure = error;
      failureTrace = trace;
    }

    await _setRating(
      chatId,
      messageId,
      annotation: annotation,
      feedbackId: message['feedbackId'],
    );
    _remembered.remove(key);

    if (failure != null) Error.throwWithStackTrace(failure, failureTrace!);
  }

  /// Takes the rating off [messageId] in [chatId]: the message's thumb and
  /// what was said with it, then its evaluation. Open WebUI's client never
  /// removes a rating; this leaves the message as one never rated.
  ///
  /// The message is cleared first, and the evaluation deleted only once the
  /// chat reads back cleared (the server keeps an unfinished answer as it
  /// stored it: [RatingNotCleared]), so the message never names an
  /// evaluation that is gone. When the delete or that read fails, the
  /// evaluation is looked up: gone, the message stays cleared; still there,
  /// its thumb goes back on the message unless a newer rating is there by
  /// then. An evaluation that ends up named by no message is remembered,
  /// and the next removal deletes it.
  Future<void> remove({required String chatId, required String messageId}) =>
      _inTurn(chatId, messageId, () => _remove(chatId, messageId));

  Future<void> _remove(String chatId, String messageId) async {
    final key = _key(chatId, messageId);
    final rated = (await _open(chatId, messageId)).message;
    final annotation = rated['annotation'];
    final named = rated['feedbackId'];
    final feedbackId = named is String && named.isNotEmpty
        ? named
        : _remembered[key];
    final cleared =
        rated.containsKey('annotation') || rated.containsKey('feedbackId');
    if (cleared) {
      await _setRating(chatId, messageId, annotation: null, feedbackId: null);
    }
    if (feedbackId == null) {
      // A thumb with no evaluation: removed only if the clear landed.
      if (cleared) await _requireCleared(chatId, messageId);
      return;
    }
    try {
      await _requireCleared(chatId, messageId);
      // Already gone is as good as deleted.
      await _api.deleteFeedback(feedbackId);
      _remembered.remove(key);
    } on RatingNotCleared {
      rethrow;
    } on Object {
      // A reply lost on the way back may hide a delete that landed.
      var gone = false;
      try {
        gone = !await _api.feedbackExists(feedbackId);
      } on Object {
        // Unknown: treated as still there.
      }
      if (gone) {
        _remembered.remove(key);
        return;
      }
      try {
        final restored = await _restoreIfCleared(
          chatId,
          messageId,
          annotation: annotation,
          feedbackId: feedbackId,
        );
        if (restored) {
          _remembered.remove(key);
        } else {
          _remembered[key] = feedbackId;
        }
      } on Object catch (error, stackTrace) {
        _remembered[key] = feedbackId;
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

  /// Reads [messageId] back: [RatingNotCleared] if the server kept its
  /// rating.
  Future<void> _requireCleared(String chatId, String messageId) async {
    final message = (await _open(chatId, messageId)).message;
    if (message.containsKey('feedbackId') ||
        message.containsKey('annotation')) {
      throw RatingNotCleared(messageId);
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
    await _save(chatId, chat, history, messages, messageId, message);
    return true;
  }

  /// Sets [messageId]'s `annotation` and `feedbackId` (null takes one off)
  /// on the chat as the server holds it now, read just before: never on a
  /// copy read before another wait, which would undo what changed since.
  Future<void> _setRating(
    String chatId,
    String messageId, {
    required Object? annotation,
    required Object? feedbackId,
  }) async {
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
    await _save(chatId, chat, history, messages, messageId, message);
  }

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
