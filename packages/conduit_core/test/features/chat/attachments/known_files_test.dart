import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/attachments/known_files.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
  late AppDatabase database;
  setUp(() => database = AppDatabase(NativeDatabase.memory()));
  tearDown(() => database.close());

  Future<KnownFiles> started() async {
    final files = KnownFiles(database);
    await files.ready;
    return files;
  }

  test('a file is known again after a new start, as it was last', () async {
    final first = await started();
    check(first['tide']).isNull();
    await first.note('tide', KnownFile.file);
    await first.note('tide', KnownFile.picture);
    check(first['tide']).equals(KnownFile.picture);

    check((await started())['tide']).equals(KnownFile.picture);
  });

  test('the oldest go once there are too many', () async {
    for (var i = 0; i <= KnownFiles.maxKept; i++) {
      await database.appCacheDao.setValue(
        'known_file.v1:$i',
        'file',
        updatedAt: i,
      );
    }
    final files = await started();
    check(files['0']).isNull();
    check(files['1']).isNotNull();
    check(await database.appCacheDao.getValue('known_file.v1:0')).isNull();
  });
}
