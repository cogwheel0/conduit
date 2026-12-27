import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

final class _CacheAt extends NoNativeShareStaging {
  const _CacheAt(this.cache);

  final Directory cache;

  @override
  Future<Directory?> cacheRoot() async => cache;
}

/// What the system's pickers picked gets a path of its own.
void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('conduit_picked_');
    temp = Directory(await temp.resolveSymbolicLinks());
    addTearDown(() => temp.delete(recursive: true));
  });

  Future<T> run<T>(Future<T> Function() body) => IOOverrides.runZoned(
    body,
    getSystemTempDirectory: () => temp,
  );

  Future<List<String>> files() async => [
    await for (final entry in temp.list(recursive: true))
      if (entry is File) path.relative(entry.path, from: temp.path),
  ];

  test('the picker\'s copy moves, each time to another path, and goes with '
      'its attachment', () => run(() async {
    final copy = File('${temp.path}/picker/tides.txt')
      ..createSync(recursive: true);
    final taken = <String>[];
    for (final words in ['High at six.', 'High at seven.']) {
      copy.writeAsStringSync(words);
      final file = await takePickedFile(copy.path);
      taken.add(file.path);
      check(await file.readAsString()).equals(words);
      check(path.basename(file.path)).endsWith('-tides.txt');
      check(copy.existsSync()).isFalse();
    }
    check(taken.toSet()).length.equals(2);

    check(await cleanupTerminalAttachmentFile(taken.first)).isTrue();
    check(await files()).length.equals(1);
  }));

  test('the picker\'s copy moves from a cache folder of the host too, with the '
      'folder made for it', () async {
    final cache = await Directory.systemTemp.createTemp('conduit_cache_');
    addTearDown(() => cache.delete(recursive: true));
    final before = ShareStagingPort.hostDefault;
    ShareStagingPort.hostDefault = _CacheAt(cache);
    addTearDown(() => ShareStagingPort.hostDefault = before);
    final alone = File('${cache.path}/file_picker/17/tides.txt');
    final beside = File('${cache.path}/file_picker/18/tides.txt');
    final other = File('${cache.path}/file_picker/18/herons.txt');
    final direct = File('${cache.path}/photo.jpg');
    for (final copy in [alone, beside, other, direct]) {
      copy
        ..createSync(recursive: true)
        ..writeAsStringSync('High at six.');
    }
    await run(() async {
      for (final copy in [alone, beside, direct]) {
        final file = await takePickedFile(copy.path);
        check(await file.readAsString()).equals('High at six.');
        check(copy.existsSync()).isFalse();
      }
    });
    check(alone.parent.existsSync()).isFalse();
    check(other.existsSync()).isTrue();
  });

  test('a file that is not the app\'s is copied, and stays', () async {
    final elsewhere = await Directory.systemTemp.createTemp('conduit_other_');
    addTearDown(() => elsewhere.delete(recursive: true));
    final original = File('${elsewhere.path}/tides.txt')
      ..writeAsStringSync('High at six.');
    await run(() async {
      final file = await takePickedFile(original.path);
      check(await file.readAsString()).equals('High at six.');
      check(original.existsSync()).isTrue();
      await check(takePickedFile('${elsewhere.path}/gone.txt'))
          .throws<FileSystemException>();
      check(await files()).length.equals(1);
    });
  });

  test('what an earlier run left behind goes after a week', () => run(() async {
    final copy = File('${temp.path}/tides.txt')..writeAsStringSync('High.');
    await takePickedFile(copy.path);
    final now = DateTime.now();
    await sweepPickedFiles(now: now.add(const Duration(days: 6)));
    check(await files()).length.equals(1);
    await sweepPickedFiles(now: now.add(const Duration(days: 8)));
    check(await files()).isEmpty();
  }));
}
