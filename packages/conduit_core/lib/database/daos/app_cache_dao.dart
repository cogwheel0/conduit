import 'package:drift/drift.dart';

import '../app_database.dart';
import '../tables/app_cache.dart';

part 'app_cache_dao.g.dart';

/// Before a chat's id: the notes of who answered it (`ChatConnectionNote`),
/// kept on this device only.
const String kChatConnectionKeyPrefix = 'chat.connection.v1:';

/// Accessor for the per-server [AppCache] key-value table (offline-fallback
/// caches: local user, avatar, backend config, tools, default model, models).
@DriftAccessor(tables: [AppCache])
class AppCacheDao extends DatabaseAccessor<AppDatabase>
    with _$AppCacheDaoMixin, LastingWatches {
  AppCacheDao(super.db);

  Future<String?> getValue(String key) async {
    final row = await (select(
      appCache,
    )..where((t) => t.key.equals(key))).getSingleOrNull();
    return row?.value;
  }

  Future<void> setValue(String key, String value, {int updatedAt = 0}) {
    return into(appCache).insertOnConflictUpdate(
      AppCacheCompanion.insert(
        key: key,
        value: value,
        updatedAt: Value(updatedAt),
      ),
    );
  }

  Future<void> deleteKey(String key) {
    return (delete(appCache)..where((t) => t.key.equals(key))).go();
  }

  Future<void> deleteKeys(Iterable<String> keys) {
    return (delete(appCache)..where((t) => t.key.isIn(keys))).go();
  }

  /// Moves [from]'s entry, if there is one, to [to], over what was there.
  Future<void> moveKey(String from, String to) => transaction(() async {
    final row = await (select(
      appCache,
    )..where((t) => t.key.equals(from))).getSingleOrNull();
    if (row == null) return;
    await setValue(to, row.value, updatedAt: row.updatedAt);
    await deleteKey(from);
  });

  /// Sets [key]'s write time without rewriting its value.
  Future<void> touch(String key, {required int updatedAt}) {
    return (update(appCache)..where((t) => t.key.equals(key))).write(
      AppCacheCompanion(updatedAt: Value(updatedAt)),
    );
  }

  /// Keys that start with [prefix], most recently written first. Values are
  /// not read.
  Future<List<String>> keysWithPrefix(String prefix) async {
    final query = selectOnly(appCache)
      ..addColumns([appCache.key])
      ..where(_startsWith(prefix))
      ..orderBy([
        OrderingTerm.desc(appCache.updatedAt),
        OrderingTerm.desc(appCache.key),
      ]);
    return [
      for (final row in await query.get())
        if (row.read(appCache.key) case final String key) key,
    ];
  }

  Future<void> deleteKeysWithPrefix(String prefix) {
    return (delete(appCache)..where((_) => _startsWith(prefix))).go();
  }

  Future<List<AppCacheData>> entriesWithPrefix(String prefix) {
    return (select(appCache)
          ..where((_) => _startsWith(prefix))
          ..orderBy([
            (t) => OrderingTerm.asc(t.updatedAt),
            (t) => OrderingTerm.asc(t.key),
          ]))
        .get();
  }

  /// The notes of who answered each chat ([kChatConnectionKeyPrefix]). One of a
  /// chat no longer here goes after a month: it was written as its chat was
  /// deleted. A new chat may take a while to be stored after its note.
  Future<List<AppCacheData>> readChatConnections() async {
    final chat = attachedDatabase.chats;
    await (delete(appCache)..where(
          (t) =>
              _startsWith(kChatConnectionKeyPrefix) &
              t.updatedAt.isSmallerThanValue(
                DateTime.now()
                    .subtract(const Duration(days: 30))
                    .millisecondsSinceEpoch,
              ) &
              notExistsQuery(
                attachedDatabase.select(chat)..where(
                  (c) => c.id.equalsExp(
                    t.key.substr(kChatConnectionKeyPrefix.length + 1),
                  ),
                ),
              ),
        ))
        .go();
    return entriesWithPrefix(kChatConnectionKeyPrefix);
  }

  // An exact, case-sensitive prefix match; LIKE would treat `_` and `%` in
  // [prefix] as wildcards and ignore ASCII case.
  Expression<bool> _startsWith(String prefix) =>
      appCache.key.substr(1, prefix.length).equals(prefix);
}
