import 'dart:io';

import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/file_length_check.dart';

/// A message that holds [part].
Condition<Object?> _has(String part) =>
    (it) => it.isA<String>().contains(part);

void main() {
  test('the cap skips generated, vendored and reference code', () {
    for (final path in [
      'lib/features/chat/chat_page.dart',
      'test/features/chat/chat_page_test.dart',
      'packages/conduit_core/lib/src/sync.dart',
      'ios/ConduitScreens/Sources/ChatPage.swift',
      'desktop/crates/app/src/views/chat.rs',
      'android/app/src/main/kotlin/MainActivity.kt',
    ]) {
      check(because: path, isCapped(path)).isTrue();
    }
    for (final path in [
      'lib/models/chat.g.dart',
      'lib/models/chat.freezed.dart',
      'lib/l10n/app_localizations_en.dart',
      'ios/Runner/ConduitPlatformApis.g.swift',
      'android/app/src/main/kotlin/ConduitPlatformApis.g.kt',
      'ios/ConduitProtocol/Sources/ConduitProtocol/Generated.swift',
      'ios/ConduitStrings/Sources/ConduitStrings/ConduitStrings.generated.swift',
      'desktop/crates/protocol/src/generated.rs',
      'desktop/crates/protocol/src/wire_entries.rs',
      'ios/ConduitProtocol/Sources/ConduitProtocol/WireEntries.swift',
      'packages/conduit_protocol/lib/src/generated/wire_entries.dart',
      'packages/conduit_core/lib/l10n/core_strings.dart',
      'packages/conduit_protocol/test/src/protocol_goldens.dart',
      'desktop/vendor/gpui-pre/src/window.rs',
      'third_party/just_audio/lib/just_audio.dart',
      'hermes-src/agent.rs',
      'README.md',
    ]) {
      check(because: path, isCapped(path)).isFalse();
    }
  });

  test('lines count as wc -l does, plus an unterminated last line', () {
    check(countLines('')).equals(0);
    check(countLines('a\nb\n')).equals(2);
    check(countLines('a\nb')).equals(2);
  });

  test(
    'listed files may shrink but not grow, and must leave under the cap',
    () {
      final allowlist = {
        'big.dart': 1600,
        'shrunk.dart': 1600,
        'gone.dart': 1600,
      };
      check(
        checkLengths({
          'big.dart': 1590,
          'shrunk.dart': 1500,
          'new.dart': 1501,
          'small.dart': 1500,
        }, allowlist),
      ).deepEquals([
        _has('shrunk.dart is 1500 lines, under the cap'),
        _has('new.dart is 1501 lines, over the cap'),
        _has('gone.dart is gone'),
      ]);
      check(checkLengths({'big.dart': 1601}, {'big.dart': 1600}))
          .deepEquals([_has('big.dart grew to 1601 lines')]);
    },
  );

  test('the list only shrinks against its baseline', () {
    final baseline = {'a.dart': 1600, 'b.dart': 1700};
    check(checkAllowlistGrowth(baseline, {'a.dart': 1550})).isEmpty();
    check(checkAllowlistGrowth(baseline, {'a.dart': 1601, 'c.dart': 1501}))
        .deepEquals([_has('a.dart: ceiling raised'), _has('c.dart joined')]);
    // An entry may catch up with what the file already was on the baseline.
    check(
      checkAllowlistGrowth(baseline, {
        'a.dart': 1650,
        'c.dart': 1501,
        'd.dart': 1502,
      }, lengthAtBase: (path) => {'a.dart': 1650, 'c.dart': 1501}[path]),
    ).deepEquals([_has('d.dart joined')]);
    // With nothing over the cap, the list written is one the check reads.
    check(readAllowlist(formatAllowlist({'a.dart': 10}))).isEmpty();
  });

  test('CLI checks the working tree and the committed list', () async {
    final root = Directory.systemTemp.createTempSync('file-length-');
    addTearDown(() => root.deleteSync(recursive: true));
    void write(String path, int lines) => File('${root.path}/$path')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('//\n' * lines);
    void list(String entries) => File('${root.path}/$allowlistPath')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('version: 1\nfiles:\n$entries');
    Future<void> git(List<String> args) async {
      final result = await Process.run('git', [
        '-c',
        'user.name=Length test',
        '-c',
        'user.email=length@example.invalid',
        '-c',
        'commit.gpgsign=false',
        ...args,
      ], workingDirectory: root.path);
      check(because: '${result.stderr}', result.exitCode).equals(0);
    }

    Future<ProcessResult> run() => Process.run('dart', [
      File('tool/file_length_check.dart').absolute.path,
      '--root',
      root.path,
    ]);

    write('lib/big.dart', 1600);
    write('lib/small.dart', 10);
    list('  lib/big.dart: 1600\n');
    await git(['init', '--quiet']);
    await git(['add', '.']);
    await git(['commit', '--quiet', '-m', 'Baseline']);
    final clean = await run();
    check(because: '${clean.stderr}', clean.exitCode).equals(0);

    write('lib/big.dart', 1601);
    list('  lib/big.dart: 1601\n');
    write('lib/new.dart', 1501);
    final grown = await run();
    check(grown.exitCode).equals(1);
    check('${grown.stderr}')
      ..contains('lib/big.dart: ceiling raised')
      ..contains('lib/new.dart is 1501 lines, over the cap');
  });
}
