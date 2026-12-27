import 'dart:convert';
import 'dart:io';

import 'package:conduit_services/src/held_files_folder.dart';
import 'package:test/test.dart';

const _prefix = 'conduit-test-files-';

/// Locks the file it is given, as another run of the app would, until its
/// input ends.
const _locker = '''
import 'dart:io';
void main(List<String> args) async {
  final owner = await File(args.single).open(mode: FileMode.append);
  await owner.lock(FileLock.exclusive);
  stdout.writeln('locked');
  await stdin.drain<void>();
  exit(0);
}
''';

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('held-files-folder-');
  });
  tearDown(() => root.delete(recursive: true));

  /// A folder with a file in it, and its lock file unless [owned] is false.
  Directory folder(String name, {bool owned = true}) {
    final made = Directory('${root.path}/$name')..createSync();
    if (owned) File('${made.path}/.owner').createSync();
    File('${made.path}/note').writeAsStringSync('Herons at dawn.');
    return made;
  }

  test('a folder another process holds stays until that process ends',
      () async {
    final held = folder('${_prefix}live');
    final stale = folder('${_prefix}stale');
    final script = File('${root.path}/locker.dart')..writeAsStringSync(_locker);
    final process = await Process.start(Platform.resolvedExecutable, [
      script.path,
      '${held.path}/.owner',
    ]);
    addTearDown(process.kill);
    final said = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    expect(await said.first, 'locked');

    await HeldFilesFolders(_prefix, root: root).sweepLeftovers();
    expect(stale.existsSync(), isFalse);
    expect(File('${held.path}/note').existsSync(), isTrue);

    await process.stdin.close();
    expect(await process.exitCode, 0);
    await HeldFilesFolders(_prefix, root: root).sweepLeftovers();
    expect(held.existsSync(), isFalse);
  });

  test('a folder that could not be emptied keeps its lock file, and goes the '
      'next time', () async {
    final stale = folder('${_prefix}stale');
    final shut = Directory('${stale.path}/shut')..createSync();
    File('${shut.path}/page').writeAsStringSync('Terns.');
    Process.runSync('chmod', ['555', shut.path]);
    addTearDown(() {
      if (shut.existsSync()) Process.runSync('chmod', ['755', shut.path]);
    });

    await HeldFilesFolders(_prefix, root: root).sweepLeftovers();
    expect(File('${stale.path}/note').existsSync(), isFalse);
    expect(File('${stale.path}/.owner').existsSync(), isTrue);

    Process.runSync('chmod', ['755', shut.path]);
    await HeldFilesFolders(_prefix, root: root).sweepLeftovers();
    expect(stale.existsSync(), isFalse);
  }, testOn: '!windows');

  test('only a folder of its own name, with a lock file, is deleted',
      () async {
    final other = folder('conduit-other-files-stale');
    final unowned = folder('${_prefix}unowned', owned: false);
    final file = File('${root.path}/${_prefix}file')..createSync();
    await HeldFilesFolders(_prefix, root: root).sweepLeftovers();
    expect(File('${other.path}/note').existsSync(), isTrue);
    expect(File('${unowned.path}/note').existsSync(), isTrue);
    expect(File('${unowned.path}/.owner').existsSync(), isFalse);
    expect(file.existsSync(), isTrue);
  });

  test('a link is not followed, as the folder, its lock file or in it',
      () async {
    final outside = folder('elsewhere');
    final alone = File('${root.path}/alone')..writeAsStringSync('kept');
    final asFolder = Link('${root.path}/${_prefix}link')
      ..createSync(outside.path);
    final asOwner = folder('${_prefix}owner-link', owned: false);
    Link('${asOwner.path}/.owner').createSync(alone.path);
    final within = folder('${_prefix}stale');
    Link('${within.path}/out').createSync(outside.path);

    await HeldFilesFolders(_prefix, root: root).sweepLeftovers();
    expect(asFolder.existsSync(), isTrue);
    expect(asOwner.existsSync(), isTrue);
    expect(within.existsSync(), isFalse);
    expect(File('${outside.path}/note').readAsStringSync(), 'Herons at dawn.');
    expect(alone.readAsStringSync(), 'kept');
  }, testOn: '!windows');
}
