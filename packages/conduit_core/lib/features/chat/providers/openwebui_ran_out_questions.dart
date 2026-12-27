import 'dart:async';

import 'package:collection/collection.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageIdentity;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:riverpod/riverpod.dart';

/// An answer, by its chat: a copy of a chat has answers of the same ids.
typedef RanOutQuestion = ({String chatId, String answerId});

/// The answers whose question ran out here: its time was up while this app
/// waited with it. One answered, refused or skipped is none, nor one that ended
/// while the app was closed or not connected: nothing says how.
///
/// Kept in the account's own database ([SyncMetaDao.keepRanOutQuestion]) for
/// this device alone, as long as the answer is what it was; those of a chat
/// that isn't stored there, a temporary one, only while the app runs.
final openWebUiRanOutQuestionsProvider =
    NotifierProvider<OpenWebUiRanOutQuestions, Set<RanOutQuestion>>(
      OpenWebUiRanOutQuestions.new,
    );

extension RanOutQuestions on Set<RanOutQuestion> {
  /// Whether answer [answerId] of chat [chatId] is one.
  bool has(String? chatId, String answerId) =>
      chatId != null &&
      contains((chatId: _stored(chatId), answerId: answerId));
}

String _stored(String chatId) => ChatStorageIdentity.parse(chatId).rawId;

class OpenWebUiRanOutQuestions extends Notifier<Set<RanOutQuestion>> {
  /// Of the chats stored here, as the database has them.
  Set<RanOutQuestion> _kept = const {};

  /// Of the others.
  Set<RanOutQuestion> _running = const {};

  @override
  Set<RanOutQuestion> build() {
    _kept = _running = const {};
    final db = ref.watch(appDatabaseProvider);
    if (db != null) {
      final kept = db.syncMetaDao.watchRanOutQuestions().listen(
        (questions) {
          _kept = questions;
          _show();
        },
        // Closed meanwhile, with its account.
        onError: (Object _) {},
      );
      ref.onDispose(kept.cancel);
      _try(db.syncMetaDao.dropRanOutQuestionsOfGoneAnswers);
    }
    return const {};
  }

  void _show() {
    final all = {..._kept, ..._running};
    if (!const SetEquality<RanOutQuestion>().equals(all, state)) state = all;
  }

  /// Those of chat [chatId], the ones kept from earlier runs too.
  Future<Set<String>> known(String chatId) async {
    final chat = _stored(chatId);
    final db = ref.read(appDatabaseProvider);
    return {
      for (final question in _running)
        if (question.chatId == chat) question.answerId,
      if (db != null)
        ...?await _try(() => db.syncMetaDao.ranOutQuestionsIn(chat)),
    };
  }

  /// The question of answer [answerId] in chat [chatId] ran out. Never fails:
  /// the account can leave meanwhile, and its database close.
  Future<void> note(String chatId, String answerId) async {
    final question = (chatId: _stored(chatId), answerId: answerId);
    final db = ref.read(appDatabaseProvider);
    if (db != null) {
      final kept = await _keep(db, question);
      if (kept != false ||
          !ref.mounted ||
          !identical(ref.read(appDatabaseProvider), db)) {
        return;
      }
    }
    _running = {..._running, question};
    _show();
  }

  /// The chat [from], which isn't stored here, goes on as [to], and may be
  /// stored under that.
  Future<void> moved(String from, String to) async {
    final (was, now) = (_stored(from), _stored(to));
    final theirs = _running.where((q) => q.chatId == was).toList();
    if (theirs.isEmpty) return;
    _running = {
      for (final question in _running)
        question.chatId == was
            ? (chatId: now, answerId: question.answerId)
            : question,
    };
    _show();
    final db = ref.read(appDatabaseProvider);
    if (db == null) return;
    for (final (chatId: _, :answerId) in theirs) {
      final question = (chatId: now, answerId: answerId);
      if (await _keep(db, question) != true || !ref.mounted) continue;
      _running = {..._running}..remove(question);
    }
  }

  /// Whether the chat is stored in [db], which has the question then; null when
  /// that could not be asked.
  Future<bool?> _keep(AppDatabase db, RanOutQuestion question) => _try(
    () => db.syncMetaDao.keepRanOutQuestion(question.chatId, question.answerId),
  );

  static Future<T?> _try<T>(Future<T> Function() ask) async {
    try {
      return await ask();
    } catch (error) {
      DebugLogger.warning(
        'ran-out-question-not-stored',
        scope: 'chat/prompts',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
  }
}
