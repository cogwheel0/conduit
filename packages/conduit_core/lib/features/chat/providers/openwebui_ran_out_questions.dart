import 'dart:async';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/providers/app_providers.dart' show isTemporaryChat;
import 'package:riverpod/riverpod.dart';

/// The answers, by id, whose question ran out here: its time was up while this
/// app waited with it. One answered, refused or skipped is none, nor one that
/// ended while the app was closed or not connected: nothing says how.
///
/// Kept in the account's own database ([SyncMetaDao.keepRanOutQuestion]) for
/// this device alone, as long as the answer is; a temporary chat's only while
/// the app runs.
final openWebUiRanOutQuestionsProvider =
    NotifierProvider<OpenWebUiRanOutQuestions, Set<String>>(
      OpenWebUiRanOutQuestions.new,
    );

class OpenWebUiRanOutQuestions extends Notifier<Set<String>> {
  Future<void> _read = Future.value();

  @override
  Set<String> build() {
    final db = ref.watch(appDatabaseProvider);
    if (db != null) {
      _read = db.syncMetaDao.ranOutQuestions().then(
        (kept) {
          if (ref.mounted && identical(ref.read(appDatabaseProvider), db)) {
            state = {...kept, ...state};
          }
        },
        // Closed meanwhile, with its account.
        onError: (Object _) {},
      );
    }
    return const {};
  }

  /// All of them, those kept from earlier runs read.
  Future<Set<String>> known() async {
    await _read;
    return state;
  }

  Future<void> note(String chatId, String answerId) async {
    state = {...state, answerId};
    if (isTemporaryChat(chatId)) return;
    await ref
        .read(appDatabaseProvider)
        ?.syncMetaDao
        .keepRanOutQuestion(answerId);
  }

  /// The answer is written anew under its id: what it asked before is gone
  /// with what it said.
  Future<void> forget(String answerId) async {
    if (state.contains(answerId)) state = {...state}..remove(answerId);
    await ref
        .read(appDatabaseProvider)
        ?.syncMetaDao
        .dropRanOutQuestion(answerId);
  }
}
