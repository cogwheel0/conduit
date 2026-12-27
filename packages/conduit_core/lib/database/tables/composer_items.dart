import 'package:drift/drift.dart';

/// What an unsent message holds beside its words: a file, web page, note or
/// knowledge each, in the order they were added. Local to this database's
/// account, as its draft (`ComposerDrafts`) is.
class ComposerItems extends Table {
  TextColumn get scope => text()();
  TextColumn get chatId => text()();
  IntColumn get position => integer()();

  /// `StoredComposerItem`, as JSON.
  TextColumn get payload => text()();

  @override
  Set<Column> get primaryKey => {scope, chatId, position};
}
