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
/// It is a fact about that answer, written once and never taken back: an
/// answer that is gone has nobody to say it of, and one whose text was edited
/// asked all the same. Kept in the account's own database
/// ([SyncMetaDao.keepRanOutQuestion]) for this device alone; those of a chat
/// that isn't stored there, a temporary one, only while the app runs.
final openWebUiRanOutQuestionsProvider =
    NotifierProvider<OpenWebUiRanOutQuestions, Set<RanOutQuestion>>(
      OpenWebUiRanOutQuestions.new,
    );

extension RanOutQuestions on Set<RanOutQuestion> {
  /// Whether answer [answerId] of chat [chatId] is one.
  bool has(String? chatId, String answerId) =>
      chatId != null && contains((chatId: _stored(chatId), answerId: answerId));
}

String _stored(String chatId) => ChatStorageIdentity.parse(chatId).rawId;

class OpenWebUiRanOutQuestions extends Notifier<Set<RanOutQuestion>> {
  /// As the database has them.
  Set<RanOutQuestion> _kept = const {};

  /// Those the database doesn't have: not yet, or not at all. One it has is let
  /// go of here, as it goes there with its chat.
  Set<RanOutQuestion> _noted = const {};

  @override
  Set<RanOutQuestion> build() {
    _kept = _noted = const {};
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
      _try(db.syncMetaDao.dropRanOutQuestionsOfGoneChats);
    }
    return const {};
  }

  void _show() {
    final all = {..._kept, ..._noted};
    if (!const SetEquality<RanOutQuestion>().equals(all, state)) state = all;
  }

  /// Those of chat [chatId], the ones kept from earlier runs too.
  Future<Set<String>> known(String chatId) async {
    final chat = _stored(chatId);
    final db = ref.read(appDatabaseProvider);
    Set<String> noted() => {
      for (final question in _noted)
        if (question.chatId == chat) question.answerId,
    };
    // Before the database is asked: one on its way there may arrive after that.
    final before = noted();
    final kept = db == null
        ? null
        : await _try(() => db.syncMetaDao.ranOutQuestionsIn(chat));
    return {
      ...before,
      ...?kept,
      if (ref.mounted && identical(ref.read(appDatabaseProvider), db))
        ...noted(),
    };
  }

  /// The question of answer [answerId] in chat [chatId] ran out. Never fails:
  /// the account can leave meanwhile, and its database close.
  Future<void> note(String chatId, String answerId) async {
    final question = (chatId: _stored(chatId), answerId: answerId);
    _noted = {..._noted, question};
    _show();
    final db = ref.read(appDatabaseProvider);
    if (db != null) await _keep(db, question);
  }

  /// The chat [from] goes on as [to], and may be stored only under that.
  Future<void> moved(String from, String to) async {
    final (was, now) = (_stored(from), _stored(to));
    final theirs = _noted.where((q) => q.chatId == was).toList();
    Set<RanOutQuestion> renamed(Set<RanOutQuestion> questions) => {
      for (final question in questions)
        question.chatId == was
            ? (chatId: now, answerId: question.answerId)
            : question,
    };
    _kept = renamed(_kept);
    _noted = renamed(_noted);
    _show();
    final db = ref.read(appDatabaseProvider);
    if (db == null) return;
    for (final (chatId: _, :answerId) in theirs) {
      await _keep(db, (chatId: now, answerId: answerId));
    }
  }

  /// Written to [db] where the chat is stored there.
  Future<void> _keep(AppDatabase db, RanOutQuestion question) async {
    final kept = await _try(
      () =>
          db.syncMetaDao.keepRanOutQuestion(question.chatId, question.answerId),
    );
    if (kept != true ||
        !ref.mounted ||
        !identical(ref.read(appDatabaseProvider), db)) {
      return;
    }
    // Until the database tells of it.
    _kept = {..._kept, question};
    _noted = {..._noted}..remove(question);
  }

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
