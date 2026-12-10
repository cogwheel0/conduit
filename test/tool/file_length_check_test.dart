import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/file_length_check.dart';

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
      expect(isCapped(path), isTrue, reason: path);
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
      'packages/conduit_core/lib/l10n/core_strings.dart',
      'packages/conduit_protocol/test/src/protocol_goldens.dart',
      'desktop/vendor/gpui-pre/src/window.rs',
      'third_party/just_audio/lib/just_audio.dart',
      'hermes-src/agent.rs',
      'README.md',
    ]) {
      expect(isCapped(path), isFalse, reason: path);
    }
  });

  test('lines count as wc -l does, plus an unterminated last line', () {
    expect(countLines(''), 0);
    expect(countLines('a\nb\n'), 2);
    expect(countLines('a\nb'), 2);
  });

  test(
    'listed files may shrink but not grow, and must leave under the cap',
    () {
      final allowlist = {
        'big.dart': 1600,
        'shrunk.dart': 1600,
        'gone.dart': 1600,
      };
      expect(
        checkLengths({
          'big.dart': 1590,
          'shrunk.dart': 1500,
          'new.dart': 1501,
          'small.dart': 1500,
        }, allowlist),
        [
          contains('shrunk.dart is 1500 lines, under the cap'),
          contains('new.dart is 1501 lines, over the cap'),
          contains('gone.dart is gone'),
        ],
      );
      expect(checkLengths({'big.dart': 1601}, {'big.dart': 1600}), [
        contains('big.dart grew to 1601 lines'),
      ]);
    },
  );

  test('the list only shrinks against its baseline', () {
    final baseline = {'a.dart': 1600, 'b.dart': 1700};
    expect(checkAllowlistGrowth(baseline, {'a.dart': 1550}), isEmpty);
    expect(checkAllowlistGrowth(baseline, {'a.dart': 1601, 'c.dart': 1501}), [
      contains('a.dart: ceiling raised'),
      contains('c.dart joined'),
    ]);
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
      expect(result.exitCode, 0, reason: result.stderr.toString());
    }

    Future<ProcessResult> check() => Process.run('dart', [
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
    final clean = await check();
    expect(clean.exitCode, 0, reason: clean.stderr.toString());

    write('lib/big.dart', 1601);
    list('  lib/big.dart: 1601\n');
    write('lib/new.dart', 1501);
    final grown = await check();
    expect(grown.exitCode, 1);
    expect(grown.stderr, contains('lib/big.dart: ceiling raised'));
    expect(grown.stderr, contains('lib/new.dart is 1501 lines, over the cap'));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
