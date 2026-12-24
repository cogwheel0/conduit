import 'package:drift/drift.dart';

/// Outbox operation queue (CDT-RFC-001 §6, §7.2).
///
/// Ships in Phase 1 so the schema is final; drained in Phase 2. No DAO in
/// Phase 1.
@DataClassName('OutboxOp')
class OutboxOps extends Table {
  @override
  List<String> get customConstraints => const [
    "CHECK (kind IN ('createChat', 'updateChat', 'deleteChat', 'requestCompletion', 'folderUpsert', 'folderDelete', 'noteCreate', 'noteUpdate', 'noteDelete', 'notePin', 'deleteMessages'))",
    "CHECK (status IN ('pending', 'inFlight', 'failed'))",
    'CHECK (attempts >= 0)',
  ];

  IntColumn get seq => integer().autoIncrement()();

  /// createChat|updateChat|deleteChat|requestCompletion|folderUpsert|folderDelete|noteCreate|noteUpdate|noteDelete|notePin|deleteMessages
  TextColumn get kind => text()();
  TextColumn get chatId => text().nullable()();
  TextColumn get payload => text().withDefault(const Constant('{}'))();

  /// pending|inFlight|failed
  TextColumn get status => text().withDefault(const Constant('pending'))();
  IntColumn get attempts => integer().withDefault(const Constant(0))();
  IntColumn get nextAttemptAt => integer().nullable()();
  TextColumn get lastError => text().nullable()();

  /// The fingerprint of what a `createChat` or `noteCreate` op sends, by which
  /// a pull knows the server's copy of it instead of storing a second one. A
  /// chat's create also notes in its payload what it sent, and goes by that
  /// (`isSentChat`). Null for every other kind.
  TextColumn get contentHash => text().nullable()();
}
