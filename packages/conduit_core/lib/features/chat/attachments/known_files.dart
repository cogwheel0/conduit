import 'dart:math';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// What the open account's files turned out to be, read from the device as
/// soon as something watches it.
final knownFilesProvider = Provider(
  (ref) => KnownFiles(ref.watch(appDatabaseProvider)),
);

/// What decides the room of a file in a chat: what is drawn there, and for a
/// card or a video whether a line of details stands under its name.
enum KnownFile { picture, video, videoWithDetails, file, fileWithDetails }

/// What files turned out to be that messages name by their id alone. With it
/// such a file has its room from the first frame when its chat is opened again.
///
/// It outlives the chat, so nothing the file says of itself is kept, its name
/// neither.
class KnownFiles {
  KnownFiles(this._database) {
    ready = _read();
  }

  static const _prefix = 'known_file.v1:';

  /// The latest ones of an account; an older one is asked for again.
  static const maxKept = 500;

  final AppDatabase? _database;
  final _files = <String, KnownFile>{};

  /// Done once what the device has is read.
  late final Future<void> ready;

  KnownFile? operator [](String id) => _files[id];

  Future<void> note(String id, KnownFile file) async {
    final database = _database;
    if (database == null) return;
    // Seen last, so the last to go.
    _files
      ..remove(id)
      ..[id] = file;
    final oldest = _files.length > maxKept ? _files.keys.first : null;
    _files.remove(oldest);
    await _try('write', () async {
      await database.appCacheDao.setValue(
        '$_prefix$id',
        file.name,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      if (oldest != null) {
        await database.appCacheDao.deleteKey('$_prefix$oldest');
      }
    });
  }

  Future<void> _read() async {
    final database = _database;
    if (database == null) return;
    await _try('read', () async {
      final kinds = KnownFile.values.asNameMap();
      final rows = await database.appCacheDao.entriesWithPrefix(_prefix);
      final old = rows.take(max(0, rows.length - maxKept));
      final noted = {..._files};
      _files
        ..clear()
        ..addAll({
          for (final row in rows.skip(old.length))
            row.key.substring(_prefix.length): ?kinds[row.value],
        });
      for (final MapEntry(:key, :value) in noted.entries) {
        _files
          ..remove(key)
          ..[key] = value;
      }
      if (old.isNotEmpty) {
        await database.appCacheDao.deleteKeys(old.map((row) => row.key));
      }
    });
  }

  Future<void> _try(String what, Future<void> Function() work) async {
    try {
      await work();
    } catch (error) {
      DebugLogger.warning(
        'known-files-$what-failed',
        scope: 'chat/attachments',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }
}
